package com.psyche.kelivo

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.browser.auth.AuthTabIntent
import androidx.browser.customtabs.CustomTabsClient
import androidx.browser.customtabs.CustomTabsIntent
import androidx.browser.customtabs.CustomTabsService
import androidx.browser.customtabs.CustomTabsServiceConnection
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.lang.ref.WeakReference

internal object OAuthHandler {
    private const val TAG = "OAuthFlow"
    private const val CHANNEL_NAME = "app.oauth"
    private const val CALLBACK_SCHEME = "psyche.kelivo"
    private const val CALLBACK_HOST = "mcp-oauth-callback"
    // A cold browser start can take several seconds before its Custom Tabs
    // service accepts the bind. Losing that bind drops KEEP_ALIVE, which is what
    // keeps the loopback listener reachable while the browser is in front.
    private const val BROWSER_BIND_TIMEOUT_MS = 5000L
    private const val BROWSER_BIND_ATTEMPTS = 2
    // Phone-number + code entry routinely takes 1-3 minutes. This is a
    // diagnostic marker only; Dart owns the real 10-minute deadline.
    private const val WATCHDOG_DELAY_MS = 100_000L

    private val mainHandler = Handler(Looper.getMainLooper())
    private val watchdog = Runnable {
        if (!launched || pendingResult == null) return@Runnable
        // Never fail, cancel, or close the browser here.
        Log.d(
            TAG,
            "watchdog: no callback after ${WATCHDOG_DELAY_MS / 1000}s, session=$sessionId" +
                " browser=$browserPackage callbackSeen=$callbackSeen",
        )
    }

    private var authorizationUri: Uri? = null
    private var browserPackage: String? = null
    private var browserConnection: BrowserConnection? = null
    private var authorizationActivity = WeakReference<OAuthAuthorizationActivity>(null)
    private var launched = false
    private var completionOnly = false
    private var pendingResult: MethodChannel.Result? = null
    private var expectedRedirectUri: Uri? = null
    private var expectedState: String? = null
    private var sessionId: String? = null
    private var host = WeakReference<Activity>(null)
    private var appContext: Context? = null
    private var callbackSeen = false
    private var keepAliveRequested = false

    fun configure(activity: Activity, messenger: BinaryMessenger) {
        host = WeakReference(activity)
        appContext = activity.applicationContext
        MethodChannel(messenger, CHANNEL_NAME).setMethodCallHandler { call, result ->
            when (call.method) {
                "authenticate" -> {
                    val current = host.get()
                    if (current == null) result.error("foreground_required", "Open ThinkBuddy to authorize this connection.", null)
                    else authenticate(current, call, result)
                }
                "cancel" -> cancel(call, result)
                else -> result.notImplemented()
            }
        }
    }

    fun detachActivity(activity: Activity) {
        if (host.get() === activity) {
            host.clear()
            // The application owns the Flutter engine and pending authorization.
            // Recreating its UI is not a user cancellation.
        }
    }

    fun handleCallback(uri: Uri): Boolean {
        // Reaching this point means the browser finished the loopback round trip
        // and handed the session back to us.
        callbackSeen = true
        val expected = expectedRedirectUri
        val state = expectedState
        val result = pendingResult
        if (expected == null || state == null || result == null) {
            Log.w(TAG, "callback ignored: no pending session")
            return false
        }
        val target = sameRedirectTarget(uri, expected)
        val stateOk = sameState(uri, state)
        val valid = validCallbackResult(uri)
        val codes = uri.getQueryParameters("code").size
        val errors = uri.getQueryParameters("error").size
        val error = uri.getQueryParameter("error") ?: "-"
        Log.d(
            TAG,
            "callback: target=$target state=$stateOk valid=$valid" +
                " completionOnly=$completionOnly" +
                " hasCode=${codes > 0} hasError=${errors > 0} error=$error",
        )
        if (!target || !stateOk || !valid) {
            // The browser handed back a URI this session cannot accept.
            Log.w(TAG, "callback rejected: target=$target state=$stateOk valid=$valid uri=$uri")
            return false
        }

        clearPending()
        result.success(uri.toString())
        Log.d(TAG, "callback delivered to Dart")
        return true
    }

    internal fun findBrowserPackage(context: Context): String? {
        val candidates = context.packageManager.queryIntentServices(
            Intent(CustomTabsService.ACTION_CUSTOM_TABS_CONNECTION),
            0,
        ).map { it.serviceInfo.packageName }.distinct()
        // AndroidX prefers a supported default browser, then tests our candidates.
        return CustomTabsClient.getPackageName(context, candidates)
    }

    internal fun authenticate(
        activity: Activity,
        call: MethodCall,
        result: MethodChannel.Result,
    ) {
        if (pendingResult != null) {
            result.error(
                "authorization_in_progress",
                "An authorization session is already in progress.",
                null,
            )
            return
        }

        val arguments = call.arguments as? Map<*, *>
        val authorizationUri = arguments?.get("url")?.toString()?.let(Uri::parse)
        val redirectUri = arguments?.get("redirectUri")?.toString()?.let(Uri::parse)
        val state = authorizationUri?.getQueryParameters("state")?.singleOrNull()
        val requestId = arguments?.get("sessionId") as? String
        if (
            authorizationUri?.scheme != "https" ||
            !validRedirectUri(redirectUri) ||
            state.isNullOrEmpty() ||
            requestId.isNullOrEmpty()
        ) {
            Log.w(
                TAG,
                "authenticate rejected: scheme=${authorizationUri?.scheme}" +
                    " redirect=$redirectUri" +
                    " statePresent=${!state.isNullOrEmpty()}" +
                    " sessionPresent=${!requestId.isNullOrEmpty()}",
            )
            result.error(
                "invalid_arguments",
                "A valid HTTPS authorization URL, state, and ThinkBuddy callback URI are required.",
                null,
            )
            return
        }

        completionOnly = arguments?.get("completionOnly") == true
        pendingResult = result
        expectedRedirectUri = redirectUri
        expectedState = state
        sessionId = requestId
        this.authorizationUri = authorizationUri
        browserPackage = findBrowserPackage(activity)
        Log.d(
            TAG,
            "authenticate: session=$requestId completionOnly=$completionOnly" +
                " redirect=$redirectUri browser=${browserPackage ?: "none"}",
        )
        // A device without a Custom Tabs provider still has a browser that can
        // show the authorization page, so launchBrowser() falls back to a plain
        // ACTION_VIEW intent instead of failing the session here.
        try {
            activity.startActivity(Intent(activity, OAuthAuthorizationActivity::class.java)
                .putExtra(OAuthAuthorizationActivity.SESSION_ID, requestId))
            // Started here, while this app is still in front, because Android 12+
            // refuses a foreground service start from the background.
            startKeepAlive(activity)
        } catch (_: ActivityNotFoundException) {
            failPending("browser_error", "Could not open the authorization window.")
        }
    }

    internal fun attachAuthorizationActivity(activity: OAuthAuthorizationActivity, requestId: String): Boolean {
        if (sessionId != requestId || pendingResult == null) {
            Log.w(TAG, "window attach ignored: session=$requestId current=$sessionId pending=${pendingResult != null}")
            return false
        }
        authorizationActivity = WeakReference(activity)
        Log.d(TAG, "window attached: session=$requestId launched=$launched browser=${browserPackage ?: "none"}")
        if (!launched) {
            val packageName = browserPackage
            if (packageName == null) {
                // No Custom Tabs provider on this device: show the page in the
                // only browser it has instead of aborting the authorization.
                launchBrowser()
            } else if (browserConnection == null) {
                bindBrowser(activity.applicationContext, requestId, packageName, attempt = 1)
            } else {
                launchBrowser()
            }
        }
        return true
    }

    /**
     * Binds the browser's Custom Tabs service, retrying once from [attempt] 1.
     * The retry is what keeps KEEP_ALIVE attached when Chrome's service is slow
     * to publish on a cold start.
     */
    private fun bindBrowser(context: Context, requestId: String, packageName: String, attempt: Int) {
        val connection = BrowserConnection(context, requestId, attempt) {
            bindBrowser(context, requestId, packageName, attempt + 1)
        }
        browserConnection = connection
        connection.connect(packageName)
    }

    /** Owns one optional service binding across authorization-window recreation. */
    private class BrowserConnection(
        private val context: Context,
        private val requestId: String,
        private val attempt: Int,
        private val retry: () -> Unit,
    ) : CustomTabsServiceConnection() {
        private val handler = Handler(Looper.getMainLooper())
        private val timeout = Runnable { finishConnecting(null, timedOut = true) }
        private var bound = false
        var connecting = true
            private set
        var client: CustomTabsClient? = null
            private set

        fun connect(packageName: String) {
            handler.postDelayed(timeout, BROWSER_BIND_TIMEOUT_MS)
            // Even a rejected bind can register a connection that needs unbinding.
            bound = true
            try {
                if (!CustomTabsClient.bindCustomTabsService(context, packageName, this)) {
                    finishConnecting(null)
                }
            } catch (_: SecurityException) {
                finishConnecting(null)
            }
        }

        override fun onCustomTabsServiceConnected(name: ComponentName, client: CustomTabsClient) {
            finishConnecting(client)
        }

        override fun onServiceDisconnected(name: ComponentName) = unavailable()
        override fun onNullBinding(name: ComponentName) = unavailable()
        override fun onBindingDied(name: ComponentName) = unavailable()

        private fun isCurrent() = browserConnection === this && sessionId == requestId

        private fun finishConnecting(client: CustomTabsClient?, timedOut: Boolean = false) {
            if (!isCurrent() || !connecting) return
            connecting = false
            this.client = client
            handler.removeCallbacks(timeout)
            if (client == null) {
                close()
                // Only a timeout is worth retrying: an explicit rejection from the
                // browser will reject the retry too.
                if (timedOut && attempt < BROWSER_BIND_ATTEMPTS) {
                    Log.d(TAG, "browser bind timed out: retrying (attempt=${attempt + 1})")
                    retry()
                    return
                }
                Log.w(
                    TAG,
                    "browser bind failed after $attempt attempt(s): keep-alive unavailable," +
                        " launching without a browser session",
                )
            }
            // Resolve against the current owner, not the Activity that started binding.
            launchBrowser()
        }

        private fun unavailable() {
            if (!isCurrent()) return
            if (connecting) finishConnecting(null)
            else close() // Losing an optional binding must not cancel an open browser.
        }

        fun close() {
            handler.removeCallbacks(timeout)
            connecting = false
            client = null
            if (bound) {
                bound = false
                try {
                    context.unbindService(this)
                } catch (_: IllegalArgumentException) {
                    // Binding was rejected before Android registered the connection.
                }
            }
        }
    }

    private fun launchBrowser() {
        if (launched) {
            Log.d(TAG, "launch skipped: already launched")
            return
        }
        val activity = authorizationActivity.get()
        if (activity == null) {
            Log.w(TAG, "launch skipped: no authorization window")
            return
        }
        if (activity.isFinishing || activity.isDestroyed) {
            Log.w(TAG, "launch skipped: window is closing")
            return
        }
        val uri = authorizationUri ?: return
        val packageName = browserPackage
        if (packageName == null) {
            Log.d(TAG, "launch: external browser (no Custom Tabs provider)")
            launchExternalBrowser(activity, uri)
            return
        }
        val connection = browserConnection ?: return
        if (connection.connecting) {
            Log.d(TAG, "launch deferred: browser service still binding")
            return
        }
        // A registered session lets the browser bind back to keep our loopback
        // listener running. Browsers that reject binding can still open the page.
        val keepAlive = Intent(activity, OAuthBrowserService::class.java)
        try {
            if (CustomTabsClient.isAuthTabSupported(activity, packageName)) {
                val session = try { connection.client?.newAuthTabSession(null, null) }
                    catch (_: SecurityException) { null }
                if (session == null) connection.close()
                val tab = AuthTabIntent.Builder().apply {
                    if (session != null) setSession(session)
                }.build()
                tab.intent.setPackage(packageName)
                if (session != null) tab.intent.putExtra("android.support.customtabs.extra.KEEP_ALIVE", keepAlive)
                launched = true
                armWatchdog()
                Log.d(TAG, "launch: AuthTab pkg=$packageName session=${session != null}")
                activity.launchAuthTab(tab, uri, CALLBACK_SCHEME)
            } else {
                val session = try { connection.client?.newSession(null) }
                    catch (_: SecurityException) { null }
                if (session == null) connection.close()
                val tab = CustomTabsIntent.Builder(session).setShowTitle(true).build()
                tab.intent.setPackage(packageName)
                tab.intent.data = uri
                if (session != null) tab.intent.putExtra("android.support.customtabs.extra.KEEP_ALIVE", keepAlive)
                launched = true
                armWatchdog()
                Log.d(TAG, "launch: CustomTab pkg=$packageName session=${session != null}")
                activity.launchCustomTab(tab.intent)
            }
        } catch (_: ActivityNotFoundException) {
            // The Custom Tabs service resolved but cannot launch (for example a
            // disabled system browser): show the page in whatever browser the
            // device has instead of failing the sign-in.
            launchExternalBrowser(activity, uri)
        }
    }

    private fun launchExternalBrowser(activity: OAuthAuthorizationActivity, uri: Uri) {
        launched = true
        armWatchdog()
        Log.d(TAG, "launch: ACTION_VIEW (plain browser)")
        try {
            activity.launchExternalBrowser(uri)
        } catch (_: ActivityNotFoundException) {
            launched = false
            failPending("no_browser", "No browser is available on this device.")
        }
    }

    private fun cancel(call: MethodCall, result: MethodChannel.Result) {
        val requestId = call.argument<String>("sessionId")
        if (requestId != null) cancelAuthorization(requestId)
        result.success(null)
    }

    internal fun cancelAuthorization(requestId: String) {
        Log.d(TAG, "cancel requested: session=$requestId current=$sessionId")
        if (sessionId == requestId) {
            failPending("authorization_cancelled", "Authorization was cancelled.")
        }
    }

    internal fun completeAuthTab(requestId: String, uri: Uri?) {
        Log.d(TAG, "auth tab result: session=$requestId hasUri=${uri != null}")
        if (sessionId != requestId) return
        if (uri == null || !handleCallback(uri)) {
            failPending("invalid_callback", "The browser returned an invalid authorization callback.")
        }
    }

    private fun failPending(code: String, message: String) {
        val result = pendingResult
        if (result == null) {
            Log.w(TAG, "fail ignored (no pending result): code=$code message=$message")
            return
        }
        Log.w(TAG, "fail: code=$code message=$message")
        clearPending()
        result.error(code, message, null)
    }

    private fun clearPending() {
        pendingResult = null
        expectedRedirectUri = null
        expectedState = null
        sessionId = null
        authorizationUri = null
        browserPackage = null
        val connection = browserConnection
        browserConnection = null
        connection?.close()
        launched = false
        completionOnly = false
        callbackSeen = false
        mainHandler.removeCallbacks(watchdog)
        // Every ending reaches clearPending(): callback, cancel, and platform
        // failure, so the foreground notification cannot outlive the session.
        stopKeepAlive()
        val owner = authorizationActivity.get()
        authorizationActivity.clear()
        owner?.finish()
    }

    private fun armWatchdog() {
        mainHandler.removeCallbacks(watchdog)
        mainHandler.postDelayed(watchdog, WATCHDOG_DELAY_MS)
    }

    /**
     * Android 12+ rejects a foreground service started from the background, so
     * this runs while the authorization window is still in front. A refused
     * start only loses the keep-alive; the authorization continues.
     */
    private fun startKeepAlive(activity: Activity) {
        val context = appContext ?: activity.applicationContext
        if (keepAliveRequested) return
        keepAliveRequested = true
        try {
            ContextCompat.startForegroundService(context, Intent(context, OAuthKeepAliveService::class.java))
            Log.d(TAG, "keep-alive: foreground service requested")
        } catch (error: IllegalStateException) {
            // ForegroundServiceStartNotAllowedException: the process was no
            // longer in the foreground when the service was requested.
            Log.w(TAG, "keep-alive unavailable: ${error.message}")
        } catch (error: RuntimeException) {
            Log.w(TAG, "keep-alive unavailable: $error")
        }
    }

    private fun stopKeepAlive() {
        val context = appContext ?: return
        if (!keepAliveRequested) return
        keepAliveRequested = false
        try {
            // Stops the started service. Its own onDestroy removes the
            // notification, which is safe because nothing binds to it.
            context.stopService(Intent(context, OAuthKeepAliveService::class.java))
            Log.d(TAG, "keep-alive: foreground service stopped")
        } catch (error: RuntimeException) {
            Log.w(TAG, "keep-alive stop failed: $error")
        }
    }

    private fun validRedirectUri(uri: Uri?): Boolean =
        uri != null &&
            uri.scheme.equals(CALLBACK_SCHEME, ignoreCase = true) &&
            uri.host.equals(CALLBACK_HOST, ignoreCase = true) &&
            uri.pathSegments.size == 1 &&
            uri.pathSegments.first().isNotEmpty() &&
            uri.query == null &&
            uri.fragment == null

    private fun sameRedirectTarget(actual: Uri, expected: Uri): Boolean =
        actual.scheme.equals(expected.scheme, ignoreCase = true) &&
            actual.host.equals(expected.host, ignoreCase = true) &&
            actual.port == expected.port &&
            actual.path == expected.path &&
            actual.fragment == null

    private fun validCallbackResult(uri: Uri): Boolean {
        if (uri.getQueryParameters("iss").size > 1) return false
        val codes = uri.getQueryParameters("code")
        val errors = uri.getQueryParameters("error")
        if (completionOnly) return codes.isEmpty() && errors.isEmpty()
        return (codes.size == 1 && codes.first().isNotEmpty() && errors.isEmpty()) ||
            (errors.size == 1 && errors.first().isNotEmpty() && codes.isEmpty())
    }

    private fun sameState(actual: Uri, expected: String): Boolean =
        actual.getQueryParameters("state").let { states ->
            states.size == 1 && states.first() == expected
        }
}
