package app.justyo.android

import android.content.Context
import com.android.installreferrer.api.InstallReferrerClient
import com.android.installreferrer.api.InstallReferrerClient.InstallReferrerResponse
import com.android.installreferrer.api.InstallReferrerStateListener

/**
 * The referrer Google Play kept for this install (Play Install Referrer: the Play Store app on the phone answers, no
 * request of Yo's own). [done] gets the referrer (null: none) and whether that answer is final; a passing failure
 * (the Play Store busy or gone for a moment) is not, so it is asked again at the next start.
 */
internal object InstallReferrer {
    fun read(context: Context, done: (referrer: String?, final: Boolean) -> Unit) {
        val client = InstallReferrerClient.newBuilder(context).build()
        runCatching {
            client.startConnection(object : InstallReferrerStateListener {
                override fun onInstallReferrerSetupFinished(code: Int) {
                    when (code) {
                        InstallReferrerResponse.OK ->
                            done(runCatching { client.installReferrer.installReferrer }.getOrNull(), true)
                        InstallReferrerResponse.FEATURE_NOT_SUPPORTED, InstallReferrerResponse.DEVELOPER_ERROR,
                        InstallReferrerResponse.PERMISSION_ERROR -> done(null, true)
                        else -> done(null, false)
                    }
                    runCatching { client.endConnection() }
                }

                override fun onInstallReferrerServiceDisconnected() {}
            })
        }.onFailure { done(null, false) }
    }
}
