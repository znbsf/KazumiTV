package com.example.kazumi

import android.content.Context
import android.graphics.ImageFormat
import android.media.ImageReader
import android.net.Uri
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import org.mozilla.geckoview.AllowOrDeny
import org.mozilla.geckoview.GeckoDisplay
import org.mozilla.geckoview.GeckoResult
import org.mozilla.geckoview.GeckoRuntime
import org.mozilla.geckoview.GeckoRuntimeSettings
import org.mozilla.geckoview.GeckoSession
import org.mozilla.geckoview.GeckoSessionSettings
import org.mozilla.geckoview.WebExtension
import org.mozilla.geckoview.WebRequestError

/** One process runtime, one private headless session per load. Never retain the Activity. */
internal class GeckoParserBridge(context: Context, private val messenger: BinaryMessenger) {
    private val app = context.applicationContext
    private val channel = MethodChannel(messenger, CHANNEL)
    private class Page {
        val session = GeckoSession(GeckoSessionSettings.Builder()
            .usePrivateMode(true)
            .userAgentMode(GeckoSessionSettings.USER_AGENT_MODE_DESKTOP)
            .viewportMode(GeckoSessionSettings.VIEWPORT_MODE_DESKTOP)
            .build())
        // A display-less GeckoSession has a 0x0 viewport. Give responsive
        // players a real layout without overlaying the TV or taking focus.
        private val reader = ImageReader.newInstance(640, 360, ImageFormat.PRIVATE, 2)
        private var display: GeckoDisplay? = null

        fun open(engine: GeckoRuntime, url: String, onFailure: () -> Unit) {
            session.open(engine)
            reader.setOnImageAvailableListener({
                try {
                    it.acquireLatestImage()?.close()
                } catch (_: IllegalStateException) {
                    // A final frame may be queued at teardown.
                } catch (_: UnsupportedOperationException) {
                    it.setOnImageAvailableListener(null, null)
                    onFailure()
                }
            }, null)
            display = session.acquireDisplay()
            display?.surfaceChanged(GeckoDisplay.SurfaceInfo.Builder(reader.surface).size(640, 360).build())
            session.setActive(true)
            session.loadUri(url)
        }

        fun close() {
            reader.setOnImageAvailableListener(null, null)
            try {
                display?.let {
                    it.surfaceDestroyed()
                    session.releaseDisplay(it)
                }
            } finally {
                reader.close()
                if (session.isOpen) session.close()
            }
        }
    }

    private val sessions = mutableMapOf<Int, Page>()
    private var detached = false

    init {
        channel.setMethodCallHandler(::handle)
    }

    fun detach() {
        detached = true
        channel.setMethodCallHandler(null)
        sessions.keys.toList().forEach { close(it) }
    }

    private fun close(id: Int) {
        val page = sessions.remove(id) ?: return
        extension?.let { page.session.webExtensionController.setMessageDelegate(it, null, APP) }
        page.close()
    }

    private fun handle(call: MethodCall, reply: MethodChannel.Result) {
        val id = call.argument<Int>("id")
        try {
            when {
                call.method == "isAvailable" -> reply.success(!detached)
                call.method == "prepare" -> prepare(app).accept(
                    { reply.success(!detached && it != null) },
                    { error ->
                        Log.w("KazumiGecko", "Extension unavailable: ${error?.javaClass?.simpleName}")
                        reply.success(false)
                    }
                )
                id == null -> reply.error("invalid", "Missing load ID", null)
                call.method == "close" -> {
                    close(id)
                    reply.success(null)
                }
                call.method == "open" -> {
                    val url = requireNotNull(call.argument<String>("url"))
                    require(networkUrl(url) && id !in sessions)
                    open(id, url)
                    reply.success(null)
                }
                else -> reply.notImplemented()
            }
        } catch (e: Exception) {
            if (id != null) close(id)
            reply.error("gecko", e.javaClass.simpleName, null)
        } catch (e: LinkageError) {
            if (id != null) close(id)
            reply.error("gecko", "GeckoView unavailable", null)
        }
    }

    private fun open(id: Int, url: String) {
        val addon = checkNotNull(extension)
        val page = Page()
        val session = page.session
        val events = MethodChannel(messenger, "$CHANNEL/$id")
        sessions[id] = page
        fun signal(kind: String, value: String = "", body: String? = null) {
            if (sessions[id] === page) {
                val field = if (kind == "status") "detail" else "playlist"
                events.invokeMethod(kind, mapOf("url" to value, field to body))
            }
        }
        session.navigationDelegate = object : GeckoSession.NavigationDelegate {
            override fun onLoadError(
                session: GeckoSession, uri: String?, error: WebRequestError
            ): GeckoResult<String>? {
                signal("status", uri ?: url, "loadError=${error.code}")
                signal("failed")
                return null
            }

            override fun onLoadRequest(
                session: GeckoSession, request: GeckoSession.NavigationDelegate.LoadRequest
            ): GeckoResult<AllowOrDeny>? =
                if (networkUrl(request.uri)) null else GeckoResult.deny()

            override fun onSubframeLoadRequest(
                session: GeckoSession, request: GeckoSession.NavigationDelegate.LoadRequest
            ): GeckoResult<AllowOrDeny>? {
                if (request.uri == "about:blank" || request.uri == "about:srcdoc") return null
                if (!networkUrl(request.uri)) return GeckoResult.deny()
                signal("frame", request.uri)
                return null
            }
        }
        session.contentDelegate = object : GeckoSession.ContentDelegate {
            override fun onCrash(session: GeckoSession) = signal("failed")
            override fun onKill(session: GeckoSession) = signal("failed")
        }
        session.webExtensionController.setMessageDelegate(addon, object : WebExtension.MessageDelegate {
            override fun onMessage(
                nativeApp: String, message: Any, sender: WebExtension.MessageSender
            ): GeckoResult<Any>? {
                if (sender.session !== session || message !is JSONObject) return null
                val kind = message.optString("kind")
                val src = message.optString("url")
                if (!networkUrl(src)) return null
                if (kind == "status") {
                    val detail = message.optString("detail")
                    if (detail.length <= 160 && detail.matches(Regex("[a-zA-Z0-9= ]+"))) {
                        signal(kind, src, detail)
                    }
                }
                if (kind == "media" || kind == "frame") signal(kind, src)
                if (sender.isTopLevel && kind in listOf("mirror", "region", "login", "hls403", "hls404", "hls410")) {
                    signal(kind, src)
                }
                if (kind == "playlist") {
                    val body = message.optString("playlist")
                    if (body.length <= 2097152 && body.trimStart().startsWith("#EXTM3U")) {
                        signal(kind, src, body)
                    }
                }
                return null
            }
        }, APP)
        page.open(checkNotNull(runtime), url) { signal("failed") }
    }

    companion object {
        private const val CHANNEL = "kazumi.tv/gecko"
        private const val APP = "kazumi"
        private const val ID = "parser@kazumi.local"
        private var runtime: GeckoRuntime? = null
        private var extension: WebExtension? = null
        private var loading: GeckoResult<WebExtension>? = null

        private fun networkUrl(value: String): Boolean {
            if (value.length !in 1..8192) return false
            val uri = Uri.parse(value)
            return uri.scheme in listOf("http", "https") && !uri.host.isNullOrEmpty() && uri.userInfo == null
        }

        private fun prepare(app: Context): GeckoResult<WebExtension> {
            loading?.let { return it }
            val engine = runtime ?: GeckoRuntime.create(
                app, GeckoRuntimeSettings.Builder().remoteDebuggingEnabled(false).build()
            ).also { runtime = it }
            val controller = engine.webExtensionController
            val result = controller.ensureBuiltIn("resource://android/assets/kazumi-parser/", ID)
                .then<WebExtension> { addon ->
                    val installed = requireNotNull(addon)
                    if (installed.metaData.allowedInPrivateBrowsing) GeckoResult.fromValue(installed)
                    else controller.setAllowedInPrivateBrowsing(installed, true)
                }
            loading = result
            result.accept({ extension = it }, { loading = null })
            return result
        }
    }
}
