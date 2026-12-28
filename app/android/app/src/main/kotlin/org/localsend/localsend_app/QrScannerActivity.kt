package org.localsend.localsend_app

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.PorterDuff
import android.graphics.PorterDuffXfermode
import android.graphics.RectF
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.os.Bundle
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import androidx.appcompat.app.AppCompatActivity
import androidx.camera.core.Camera
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.MultiFormatReader
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.RGBLuminanceSource
import com.google.zxing.common.HybridBinarizer
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

class QrScannerActivity : AppCompatActivity() {

    companion object {
        const val EXTRA_QR_RESULT = "qr_result"
        private const val REQUEST_CODE_CAMERA = 101
        private const val REQUEST_CODE_GALLERY = 102
    }

    private lateinit var previewView: PreviewView
    private lateinit var torchButton: TextView
    private lateinit var cameraExecutor: ExecutorService
    private val handledResult = AtomicBoolean(false)
    private var camera: Camera? = null
    private var torchEnabled = false

    private val qrReader: MultiFormatReader by lazy {
        MultiFormatReader().apply {
            setHints(
                mapOf(
                    DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE),
                    DecodeHintType.TRY_HARDER to true,
                )
            )
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        cameraExecutor = Executors.newSingleThreadExecutor()
        setContentView(buildContentView())

        if (hasCameraPermission()) {
            startCamera()
        } else {
            ActivityCompat.requestPermissions(this, arrayOf(Manifest.permission.CAMERA), REQUEST_CODE_CAMERA)
        }
    }

    override fun onDestroy() {
        cameraExecutor.shutdown()
        super.onDestroy()
    }

    private fun hasCameraPermission(): Boolean {
        return ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQUEST_CODE_CAMERA) {
            if (grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED) {
                startCamera()
            } else {
                Toast.makeText(this, "未授予相机权限，可使用下方「从相册选择」导入二维码", Toast.LENGTH_LONG).show()
            }
        }
    }

    private fun buildContentView(): View {
        val root = FrameLayout(this).apply {
            setBackgroundColor(Color.BLACK)
        }

        previewView = PreviewView(this).apply {
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            )
            scaleType = PreviewView.ScaleType.FILL_CENTER
        }
        root.addView(previewView)

        val overlay = ViewFinderOverlay(this).apply {
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            )
        }
        root.addView(overlay)

        val topBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(12), dp(42), dp(12), dp(12))
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.TOP,
            )
        }

        val closeBtn = createOverlayPill("关闭") {
            setResult(Activity.RESULT_CANCELED)
            finish()
        }
        val titleView = TextView(this).apply {
            text = "扫描频道二维码"
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 17f)
            typeface = Typeface.DEFAULT_BOLD
            gravity = Gravity.CENTER
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        torchButton = createOverlayPill("手电筒") {
            toggleTorch()
        }

        topBar.addView(closeBtn)
        topBar.addView(titleView)
        topBar.addView(torchButton)
        root.addView(topBar)

        val bottomBar = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            setPadding(dp(24), dp(12), dp(24), dp(48))
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM,
            )
        }

        val hintView = TextView(this).apply {
            text = "将 Rmsend 频道二维码对准框内"
            setTextColor(Color.argb(230, 255, 255, 255))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
            gravity = Gravity.CENTER
        }
        val spacer = View(this).apply {
            layoutParams = LinearLayout.LayoutParams(1, dp(16))
        }
        val galleryBtn = createOverlayPill("从相册选择二维码", accent = true) {
            val intent = Intent(Intent.ACTION_GET_CONTENT).apply {
                type = "image/*"
                addCategory(Intent.CATEGORY_OPENABLE)
            }
            startActivityForResult(Intent.createChooser(intent, "选择二维码图片"), REQUEST_CODE_GALLERY)
        }

        bottomBar.addView(hintView)
        bottomBar.addView(spacer)
        bottomBar.addView(galleryBtn)
        root.addView(bottomBar)

        return root
    }

    private fun createOverlayPill(label: String, accent: Boolean = false, onClick: () -> Unit): TextView {
        val bg = GradientDrawable().apply {
            cornerRadius = dp(999).toFloat()
            setColor(if (accent) Color.parseColor("#CC009688") else Color.parseColor("#66000000"))
            setStroke(dp(1), Color.parseColor(if (accent) "#FF26A69A" else "#44FFFFFF"))
        }
        return TextView(this).apply {
            text = label
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            typeface = Typeface.DEFAULT_BOLD
            background = bg
            setPadding(dp(16), dp(9), dp(16), dp(9))
            setOnClickListener { onClick() }
        }
    }

    private fun toggleTorch() {
        val cam = camera ?: return
        if (!cam.cameraInfo.hasFlashUnit()) {
            Toast.makeText(this, "当前设备不支持闪光灯", Toast.LENGTH_SHORT).show()
            return
        }
        torchEnabled = !torchEnabled
        cam.cameraControl.enableTorch(torchEnabled)
        torchButton.text = if (torchEnabled) "关灯" else "手电筒"
    }

    private fun startCamera() {
        val providerFuture = ProcessCameraProvider.getInstance(this)
        providerFuture.addListener(
            {
                try {
                    val cameraProvider = providerFuture.get()
                    val preview = Preview.Builder().build().also {
                        it.surfaceProvider = previewView.surfaceProvider
                    }
                    val imageAnalysis = ImageAnalysis.Builder()
                        .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                        .build()
                        .also { analysis ->
                            analysis.setAnalyzer(cameraExecutor) { imageProxy ->
                                analyzeImage(imageProxy)
                            }
                        }

                    cameraProvider.unbindAll()
                    camera = cameraProvider.bindToLifecycle(
                        this,
                        CameraSelector.DEFAULT_BACK_CAMERA,
                        preview,
                        imageAnalysis,
                    )
                } catch (e: Exception) {
                    Toast.makeText(this, "启动相机失败：${e.message}", Toast.LENGTH_LONG).show()
                }
            },
            ContextCompat.getMainExecutor(this),
        )
    }

    private fun analyzeImage(imageProxy: ImageProxy) {
        if (handledResult.get()) {
            imageProxy.close()
            return
        }
        try {
            val plane = imageProxy.planes.firstOrNull() ?: return
            val buffer = plane.buffer
            val data = ByteArray(buffer.remaining())
            buffer.get(data)
            val width = imageProxy.width
            val height = imageProxy.height

            val source = PlanarYUVLuminanceSource(
                data,
                width,
                height,
                0,
                0,
                width,
                height,
                false,
            )
            val bitmap = BinaryBitmap(HybridBinarizer(source))
            val text = try {
                qrReader.decodeWithState(bitmap).text
            } catch (_: Exception) {
                null
            } finally {
                qrReader.reset()
            }

            if (!text.isNullOrBlank()) {
                deliverResult(text)
            }
        } finally {
            imageProxy.close()
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQUEST_CODE_GALLERY || resultCode != Activity.RESULT_OK) {
            return
        }
        val uri = data?.data ?: return
        decodeQrFromUri(uri)
    }

    private fun decodeQrFromUri(uri: Uri) {
        cameraExecutor.execute {
            val decoded = try {
                val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                contentResolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, bounds) }
                var sample = 1
                while (bounds.outWidth / sample > 1280 || bounds.outHeight / sample > 1280) {
                    sample *= 2
                }
                val opts = BitmapFactory.Options().apply { inSampleSize = sample }
                val bmp = contentResolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, opts) }
                    ?: return@execute
                val pixels = IntArray(bmp.width * bmp.height)
                bmp.getPixels(pixels, 0, bmp.width, 0, 0, bmp.width, bmp.height)
                val source = RGBLuminanceSource(bmp.width, bmp.height, pixels)
                val binary = BinaryBitmap(HybridBinarizer(source))
                val result = try {
                    qrReader.decodeWithState(binary).text
                } finally {
                    qrReader.reset()
                    bmp.recycle()
                }
                result
            } catch (_: Exception) {
                null
            }

            runOnUiThread {
                if (!decoded.isNullOrBlank()) {
                    deliverResult(decoded)
                } else {
                    Toast.makeText(this, "未在该图片中识别到有效二维码", Toast.LENGTH_SHORT).show()
                }
            }
        }
    }

    private fun deliverResult(text: String) {
        if (!handledResult.compareAndSet(false, true)) {
            return
        }
        runOnUiThread {
            val resultIntent = Intent().putExtra(EXTRA_QR_RESULT, text)
            setResult(Activity.RESULT_OK, resultIntent)
            finish()
        }
    }

    private fun dp(value: Int): Int {
        return TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP,
            value.toFloat(),
            resources.displayMetrics,
        ).toInt()
    }
}

private class ViewFinderOverlay(context: Context) : View(context) {
    private val maskPaint = Paint().apply {
        color = Color.argb(140, 0, 0, 0)
    }
    private val clearPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        xfermode = PorterDuffXfermode(PorterDuff.Mode.CLEAR)
    }
    private val framePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.argb(140, 255, 255, 255)
        style = Paint.Style.STROKE
        strokeWidth = dpF(1.5f)
    }
    private val cornerPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.parseColor("#26A69A")
        style = Paint.Style.STROKE
        strokeWidth = dpF(4f)
        strokeCap = Paint.Cap.ROUND
    }

    init {
        setLayerType(LAYER_TYPE_SOFTWARE, null)
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val w = width.toFloat()
        val h = height.toFloat()
        val boxSize = (minOf(w, h) * 0.66f).coerceAtMost(dpF(290f))
        val left = (w - boxSize) / 2f
        val top = (h - boxSize) / 2f - dpF(20f)
        val rect = RectF(left, top, left + boxSize, top + boxSize)
        val radius = dpF(18f)

        canvas.drawRect(0f, 0f, w, h, maskPaint)
        canvas.drawRoundRect(rect, radius, radius, clearPaint)
        canvas.drawRoundRect(rect, radius, radius, framePaint)

        val cornerLen = dpF(28f)
        // Top-left
        canvas.drawLine(left, top + radius, left, top + radius + cornerLen, cornerPaint)
        canvas.drawLine(left + radius, top, left + radius + cornerLen, top, cornerPaint)
        // Top-right
        canvas.drawLine(rect.right - radius - cornerLen, top, rect.right - radius, top, cornerPaint)
        canvas.drawLine(rect.right, top + radius, rect.right, top + radius + cornerLen, cornerPaint)
        // Bottom-left
        canvas.drawLine(left, rect.bottom - radius - cornerLen, left, rect.bottom - radius, cornerPaint)
        canvas.drawLine(left + radius, rect.bottom, left + radius + cornerLen, rect.bottom, cornerPaint)
        // Bottom-right
        canvas.drawLine(rect.right - radius - cornerLen, rect.bottom, rect.right - radius, rect.bottom, cornerPaint)
        canvas.drawLine(rect.right, rect.bottom - radius - cornerLen, rect.right, rect.bottom - radius, cornerPaint)
    }

    private fun dpF(value: Float): Float {
        return TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP,
            value,
            resources.displayMetrics,
        )
    }
}
