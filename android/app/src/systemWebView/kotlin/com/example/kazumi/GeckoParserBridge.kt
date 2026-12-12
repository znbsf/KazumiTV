package com.example.kazumi

import android.content.Context
import io.flutter.plugin.common.BinaryMessenger

/** No browser dependency or channel in the standard build. */
internal class GeckoParserBridge(context: Context, messenger: BinaryMessenger) {
    fun detach() = Unit
}
