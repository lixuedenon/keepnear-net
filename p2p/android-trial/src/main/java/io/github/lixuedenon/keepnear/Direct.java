// p2p/android-trial/src/main/java/io/github/lixuedenon/keepnear/Direct.java
package io.github.lixuedenon.keepnear;

import android.content.Context;

public final class Direct {
    private Direct() {}

    public static native boolean init(Context app);

    static native String trial(String peer);
}
