package com.psyche.kelivo

import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.util.Log
import androidx.activity.ComponentActivity
import androidx.activity.result.contract.ActivityResultContracts
import androidx.browser.auth.AuthTabIntent

/** Owns browser results across recreation of the Flutter activity. */
class OAuthAuthorizationActivity : ComponentActivity() {
    private val requestId: String get() = intent.getStringExtra(SESSION_ID).orEmpty()
    private val authLauncher = AuthTabIntent.registerActivityResultLauncher(this) { result ->
        Log.d(TAG, "auth tab finished: session=$requestId code=${result.resultCode} uri=${result.resultUri != null}")
        if (result.resultCode == AuthTabIntent.RESULT_CANCELED) {
            OAuthHandler.cancelAuthorization(requestId)
        } else {
            OAuthHandler.completeAuthTab(requestId,
                if (result.resultCode == AuthTabIntent.RESULT_OK) result.resultUri else null)
        }
        finish()
    }
    private val customTabLauncher = registerForActivityResult(
        ActivityResultContracts.StartActivityForResult(),
    ) {
        // A successful custom-scheme callback completes the session first.
        // Closing the browser without one is an explicit cancellation.
        Log.d(TAG, "custom tab closed: session=$requestId")
        OAuthHandler.cancelAuthorization(requestId)
        finish()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val attached = OAuthHandler.attachAuthorizationActivity(this, requestId)
        Log.d(TAG, "authorization window created: session=$requestId attached=$attached")
        if (!attached) {
            // Process death invalidates the in-memory PKCE request. A cold app
            // starts a fresh sign-in instead of accepting an orphaned callback.
            finish()
        }
    }

    override fun onDestroy() {
        // The window can finish before a browser activity result is delivered.
        // Configuration recreation keeps the request alive.
        Log.d(TAG, "authorization window destroyed: session=$requestId finishing=$isFinishing")
        if (isFinishing && !isChangingConfigurations) {
            OAuthHandler.cancelAuthorization(requestId)
        }
        super.onDestroy()
    }

    fun launchAuthTab(tab: AuthTabIntent, uri: Uri, scheme: String) {
        tab.launch(authLauncher, uri, scheme)
    }

    fun launchCustomTab(intent: Intent) {
        customTabLauncher.launch(intent)
    }

    /**
     * Opens the authorization page in the device browser when no Custom Tabs
     * provider is installed. The callback still arrives through
     * [OAuthCallbackActivity], so the exchange does not depend on the browser.
     */
    fun launchExternalBrowser(uri: Uri) {
        startActivity(
            Intent(Intent.ACTION_VIEW, uri).addCategory(Intent.CATEGORY_BROWSABLE),
        )
    }

    companion object {
        private const val TAG = "OAuthFlow"
        const val SESSION_ID = "oauth.sessionId"
    }
}
