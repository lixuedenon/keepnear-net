// p2p/android-trial/src/main/java/io/github/lixuedenon/keepnear/Trial.java
package io.github.lixuedenon.keepnear;

import android.app.Activity;
import android.os.Bundle;
import android.util.Log;

public class Trial extends Activity {
    @Override
    protected void onCreate(Bundle b) {
        super.onCreate(b);
        final String peer = getIntent().getStringExtra("peer");
        new Thread(() -> {
            String r;
            try {
                System.loadLibrary("keepnear_p2p");
                r = Direct.init(getApplicationContext()) ? Direct.trial(peer) : "FAILED init";
            } catch (Throwable e) {
                r = "FAILED " + e;
            }
            Log.i("KNTRIAL", "RESULT " + r);
        }).start();
    }
}
