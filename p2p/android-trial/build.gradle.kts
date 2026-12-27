// p2p/android-trial/build.gradle.kts
// A bare app that loads the library as Keepnear on Android does: an app may
// do less than a program started from a shell (netlink, /proc).
plugins { id("com.android.application") version "8.7.3" }

android {
    namespace = "io.github.lixuedenon.keepnear"
    compileSdk = 35
    defaultConfig {
        applicationId = "io.github.lixuedenon.keepnear.trial"
        minSdk = 24
        targetSdk = 35
    }
}
