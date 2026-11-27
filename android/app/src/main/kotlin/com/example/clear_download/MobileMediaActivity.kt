package com.example.clear_download

import android.app.Activity
import android.app.AlertDialog
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.media.MediaPlayer
import android.os.Bundle
import android.view.Gravity
import android.view.ViewGroup
import android.view.WindowManager
import android.widget.Button
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.MediaController
import android.widget.TextView
import android.widget.VideoView
import java.util.concurrent.Executors

class MobileMediaActivity : Activity() {
    private var video: VideoView? = null
    private var player: MediaPlayer? = null
    private var speed = 1f
    private var resumeMs = 0
    private var wasPlaying = false
    private var ended = false
    private var prepared = false
    private val pdfWorker = Executors.newSingleThreadExecutor()
    private var renderer: PdfRenderer? = null
    private var pageIndex = 0
    private var pageCount = 0
    private var pageBitmap: Bitmap? = null
    private lateinit var image: ImageView
    private lateinit var pageLabel: TextView
    private lateinit var previous: Button
    private lateinit var next: Button

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        val uri = intent.data
        if (uri == null) {
            finish()
            return
        }
        val pdf = intent.type == "application/pdf"
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(if (pdf) Color.rgb(255, 248, 242) else Color.BLACK)
            if (android.os.Build.VERSION.SDK_INT >= 35) fitsSystemWindows = true
        }
        val toolbar = LinearLayout(this).apply {
            gravity = Gravity.CENTER_VERTICAL
            addView(Button(context).apply {
                text = "返回"
                setOnClickListener { finish() }
            })
            addView(TextView(context).apply {
                text = intent.getStringExtra("title") ?: if (pdf) "PDF" else "视频播放"
                textSize = 16f
                maxLines = 1
                ellipsize = android.text.TextUtils.TruncateAt.END
                setTextColor(if (pdf) Color.DKGRAY else Color.WHITE)
            }, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        }
        root.addView(toolbar)
        setContentView(root)
        if (pdf) {
            image = ImageView(this).apply {
                adjustViewBounds = true
                scaleType = ImageView.ScaleType.FIT_CENTER
                setBackgroundColor(Color.WHITE)
            }
            root.addView(image, LinearLayout.LayoutParams(-1, 0, 1f))
            val pagination = LinearLayout(this).apply { gravity = Gravity.CENTER }
            previous = Button(this).apply {
                text = "上一页"
                isEnabled = false
                setOnClickListener { showPdfPage(pageIndex - 1) }
            }
            next = Button(this).apply {
                text = "下一页"
                isEnabled = false
                setOnClickListener { showPdfPage(pageIndex + 1) }
            }
            pageLabel = TextView(this).apply { text = "正在打开 PDF"; gravity = Gravity.CENTER }
            pagination.addView(previous)
            pagination.addView(pageLabel, LinearLayout.LayoutParams(0, -2, 1f))
            pagination.addView(next)
            root.addView(pagination)
            pdfWorker.execute {
                try {
                    val descriptor = requireNotNull(contentResolver.openFileDescriptor(uri, "r"))
                    renderer = try {
                        PdfRenderer(descriptor)
                    } catch (error: Exception) {
                        descriptor.close()
                        throw error
                    }
                    val count = requireNotNull(renderer).pageCount
                    runOnUiThread {
                        if (!isDestroyed && !isFinishing) {
                            pageCount = count
                            if (count > 0) showPdfPage(0) else pageLabel.text = "此 PDF 没有页面"
                        }
                    }
                } catch (_: Exception) {
                    runOnUiThread { if (!isDestroyed) pageLabel.text = "无法打开此 PDF" }
                }
            }
        } else {
            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            resumeMs = intent.getIntExtra("positionMs", 0).coerceAtLeast(0)
            toolbar.addView(Button(this).apply {
                text = "倍速"
                setOnClickListener { chooseSpeed() }
            })
            val frame = FrameLayout(this)
            root.addView(frame, LinearLayout.LayoutParams(-1, 0, 1f))
            val view = VideoView(this)
            video = view
            frame.addView(view, FrameLayout.LayoutParams(-1, -1, Gravity.CENTER))
            val controller = MediaController(this).apply { setAnchorView(frame) }
            view.setMediaController(controller)
            view.setOnPreparedListener {
                prepared = true
                player = it
                if (resumeMs > 0) view.seekTo(resumeMs)
                view.start()
                applySpeed()
            }
            view.setOnCompletionListener { ended = true }
            view.setOnErrorListener { _, _, _ ->
                AlertDialog.Builder(this)
                    .setMessage("无法播放此视频，请检查文件格式或下载进度。")
                    .setPositiveButton("关闭") { _, _ -> finish() }
                    .setOnCancelListener { finish() }
                    .show()
                true
            }
            view.setVideoURI(uri)
        }
    }

    private fun showPdfPage(index: Int) {
        if (index !in 0 until pageCount) return
        previous.isEnabled = false
        next.isEnabled = false
        val viewWidth = image.width.takeIf { it > 0 } ?: resources.displayMetrics.widthPixels
        pdfWorker.execute {
            val bitmap = runCatching {
                requireNotNull(renderer).openPage(index).use { page ->
                    val scale = minOf(viewWidth.toFloat() / page.width, 2048f / maxOf(page.width, page.height))
                    Bitmap.createBitmap(
                        (page.width * scale).toInt().coerceAtLeast(1),
                        (page.height * scale).toInt().coerceAtLeast(1),
                        Bitmap.Config.ARGB_8888,
                    ).also {
                        it.eraseColor(Color.WHITE)
                        page.render(it, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                    }
                }
            }.getOrNull()
            runOnUiThread {
                if (isDestroyed || isFinishing) bitmap?.recycle()
                else {
                    if (bitmap != null) {
                        image.setImageBitmap(bitmap)
                        pageBitmap?.recycle()
                        pageBitmap = bitmap
                        pageIndex = index
                    }
                    pageLabel.text = if (bitmap == null) "无法读取此页" else "${pageIndex + 1} / $pageCount"
                    previous.isEnabled = pageIndex > 0
                    next.isEnabled = pageIndex + 1 < pageCount
                }
            }
        }
    }

    private fun chooseSpeed() {
        val speeds = floatArrayOf(0.5f, 0.75f, 1f, 1.25f, 1.5f, 2f)
        AlertDialog.Builder(this).setTitle("播放速度")
            .setSingleChoiceItems(speeds.map { "${it}×" }.toTypedArray(), speeds.indexOfFirst { it == speed }) { dialog, index ->
                speed = speeds[index]
                applySpeed()
                dialog.dismiss()
            }
            .setNegativeButton("取消", null)
            .show()
    }

    private fun applySpeed() {
        val playing = video?.isPlaying == true
        runCatching { player?.let { it.playbackParams = it.playbackParams.setSpeed(speed) } }
        if (!playing) video?.pause()
    }

    override fun onPause() {
        wasPlaying = video?.isPlaying == true
        if (prepared) resumeMs = video?.currentPosition ?: resumeMs
        video?.pause()
        super.onPause()
    }

    override fun onResume() {
        super.onResume()
        if (wasPlaying) video?.start()
    }

    override fun finish() {
        if (prepared) {
            val current = video?.currentPosition ?: 0
            val position = if (ended && current >= (video?.duration ?: 0) - 500) 0 else current
            setResult(RESULT_OK, Intent().putExtra("positionMs", position))
        }
        super.finish()
    }

    override fun onDestroy() {
        video?.stopPlayback()
        if (::image.isInitialized) image.setImageDrawable(null)
        pageBitmap?.recycle()
        pdfWorker.execute { renderer?.close() }
        pdfWorker.shutdown()
        super.onDestroy()
    }
}
