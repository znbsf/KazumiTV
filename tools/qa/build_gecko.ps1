# Local remoteqa APK only. Requires Flutter on PATH, JDK 21, Android platform
# 37.2 and Gradle 9.6.1. The normal app keeps its existing Gradle wrapper.
param(
    [string] $Gradle = 'gradle',
    [string] $InitScript,
    [switch] $Probe
)
$ErrorActionPreference = 'Stop'
Push-Location (Join-Path $PSScriptRoot '../..')
try {
    $mode = if ($Probe) { 'Debug' } else { 'Release' }
    $target = if ($Probe) { 'tools/qa/gecko_playback.dart' } else { 'lib/main.dart' }
    $platforms = if ($Probe) { 'android-x64' } else { 'android-arm,android-x64' }
    $properties = @(
        'kazumiTv=true'
        'kazumiTvGecko=true'
        'kazumiTvApplicationId=com.znbsf.kazumi.fluttertv.remoteqa'
        'kazumiTvLabel=KazumiTV-Gecko'
        'kazumiTvPublicTestSigning=true'
    )
    $flutterArgs = $properties | ForEach-Object { "--android-project-arg=$_" }
    flutter build apk --config-only "--$($mode.ToLowerInvariant())" --pub --flavor tv @flutterArgs `
        --target-platform $platforms --split-per-abi --build-name=0.4.10-gecko.3 --build-number=21003
    if ($LASTEXITCODE) { throw 'Flutter configuration failed' }
    $gradleArgs = @($properties | ForEach-Object { "-P$_" })
    if ($InitScript) { $gradleArgs += @('-I', $InitScript) }
    & $Gradle -p android --max-workers=4 --console=plain @gradleArgs `
        "-Ptarget-platform=$platforms" '-Psplit-per-abi=true' '-Pflavor=tv' `
        "-Ptarget=$target" ":app:assembleTv$mode"
    if ($LASTEXITCODE) { throw 'GeckoView build failed' }
} finally {
    Pop-Location
}
