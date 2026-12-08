package app.justyo.android

import android.os.Build

/** Whether this phone can make or use a passkey, so it is offered (sign-in, Security, Passkeys): it needs a credential
 *  provider. Play brings Google's (credentials-play-services-auth) and Android 14+ has the system's (any password
 *  manager); the F-Droid build ships no Google library, so below Android 14 it has none and offers no passkey. One the
 *  account already has (made on another phone) still shows where it can be turned off or removed. */
internal fun passkeysOffered(floss: Boolean = BuildConfig.FLOSS, sdk: Int = Build.VERSION.SDK_INT): Boolean =
    !floss || sdk >= 34
