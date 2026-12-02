package com.example.stepcoins_game

import android.content.Context
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel

// OPTIONAL: Low-latency Android STEP_DETECTOR events (one event per detected step).
// Keep your actual package declaration if it differs from the example above.
class MainActivity : FlutterActivity() {
    private var sensorManager: SensorManager? = null
    private var stepListener: SensorEventListener? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        EventChannel(flutterEngine.dartExecutor.binaryMessenger,
            "stepcoins/step_detector").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                stopListening()
                val manager = getSystemService(Context.SENSOR_SERVICE) as SensorManager
                val sensor = manager.getDefaultSensor(Sensor.TYPE_STEP_DETECTOR)
                if (sensor == null) {
                    events?.error("NO_STEP_DETECTOR",
                        "This phone has no Android step-detector sensor", null)
                    return
                }
                val listener = object : SensorEventListener {
                    override fun onSensorChanged(event: SensorEvent) {
                        if (event.sensor.type == Sensor.TYPE_STEP_DETECTOR) {
                            events?.success(1)
                        }
                    }
                    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) {}
                }
                sensorManager = manager
                if (manager.registerListener(listener, sensor, SensorManager.SENSOR_DELAY_NORMAL)) {
                    stepListener = listener
                } else {
                    events?.error("DETECTOR_FAILED",
                        "Unable to start step detector", null)
                }
            }

            override fun onCancel(arguments: Any?) {
                stopListening()
            }
        })
    }

    private fun stopListening() {
        stepListener?.let { sensorManager?.unregisterListener(it) }
        stepListener = null
    }

    override fun onDestroy() {
        stopListening()
        super.onDestroy()
    }
}
