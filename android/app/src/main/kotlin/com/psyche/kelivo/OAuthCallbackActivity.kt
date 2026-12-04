package com.psyche.kelivo

import android.app.Activity
import android.content.Intent
import android.os.Bundle
import android.util.Log

class OAuthCallbackActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        handleCallback(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleCallback(intent)
    }

    private fun handleCallback(intent: Intent?) {
        val uri = intent?.data
        val hasCode = uri?.getQueryParameter("code") != null
        val hasState = uri?.getQueryParameter("state") != null
        val error = uri?.getQueryParameter("error") ?: "-"
        Log.d(
            TAG,
            "callback activity: scheme=${uri?.scheme} host=${uri?.host} path=${uri?.path}" +
                " hasCode=$hasCode hasState=$hasState error=$error",
        )
        val delivered = uri?.let(OAuthHandler::handleCallback) == true
        if (!delivered) Log.w(TAG, "callback activity: no pending session accepted this URI")
        if (delivered) {
            // Let Android resolve the existing singleTask activity. AppTask's
            // explicit task insertion rejects a singleTask target and crashes.
            startActivity(
                Intent(this, MainActivity::class.java).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or
                        Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                },
            )
        }
        finish()
    }

    private companion object {
        const val TAG = "OAuthFlow"
    }
}
