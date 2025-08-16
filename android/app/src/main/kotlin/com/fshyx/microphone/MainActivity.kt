package com.fshyx.microphone

import android.graphics.Color
import android.os.Build
import android.os.Bundle
import androidx.core.view.WindowCompat
import io.flutter.embedding.android.FlutterActivity

class MainActivity : FlutterActivity() {
	override fun onCreate(savedInstanceState: Bundle?) {
		super.onCreate(savedInstanceState)

		// Edge-to-edge with transparent system bars; helps gesture bar blend (HyperOS 2)
		WindowCompat.setDecorFitsSystemWindows(window, false)
		window.statusBarColor = Color.TRANSPARENT
		window.navigationBarColor = Color.TRANSPARENT

		if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
			// Avoid forced contrast scrims on status/navigation bars
			window.isStatusBarContrastEnforced = false
			window.isNavigationBarContrastEnforced = false
		}
		// Leave light/dark icon appearance to Flutter's SystemUiOverlayStyle.
	}
}
