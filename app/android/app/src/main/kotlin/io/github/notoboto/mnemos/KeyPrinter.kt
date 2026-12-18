package io.github.notoboto.mnemos

import android.app.Activity
import android.os.Bundle
import android.os.CancellationSignal
import android.os.ParcelFileDescriptor
import android.print.PageRange
import android.print.PrintAttributes
import android.print.PrintDocumentAdapter
import android.print.PrintManager
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayInputStream

/**
 * Prints the recovery key page through the system print dialog, which also
 * offers «Save as PDF» (owner's decision 15.12.2026: no printing package,
 * ARCHITECTURE.md §10). The page is HTML built in memory by the app: no
 * JavaScript, no network, no file of ours. When the job is done the WebView
 * is cleared and destroyed and the page bytes are zeroed; a Kotlin String of
 * the page cannot be zeroed and is left to the garbage collector.
 */
class KeyPrinter(private val activity: Activity) : MethodChannel.MethodCallHandler {
    companion object {
        const val CHANNEL = "io.github.notoboto.mnemos/key_printer"
    }

    private var view: WebView? = null

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method != "print") return result.notImplemented()
        val page = call.argument<ByteArray>("page")
        val job = call.argument<String>("job") ?: "Mnemos"
        if (page == null || view != null) return result.success(false)
        try {
            start(page, job, result)
        } catch (e: Exception) {
            page.fill(0)
            finish()
            result.success(false)
        }
    }

    private fun start(page: ByteArray, job: String, result: MethodChannel.Result) {
        val web = WebView(activity)
        view = web
        web.settings.apply {
            javaScriptEnabled = false
            blockNetworkLoads = true
            blockNetworkImage = true
            allowFileAccess = false
            allowContentAccess = false
            domStorageEnabled = false
        }
        var answered = false
        web.webViewClient = object : WebViewClient() {
            // Nothing but the page itself is loaded.
            override fun shouldInterceptRequest(
                v: WebView,
                r: WebResourceRequest,
            ): WebResourceResponse =
                WebResourceResponse("text/plain", "utf-8", ByteArrayInputStream(ByteArray(0)))

            override fun shouldOverrideUrlLoading(v: WebView, r: WebResourceRequest) = true

            override fun onPageFinished(v: WebView, url: String?) {
                if (answered) return
                answered = true
                page.fill(0)
                val inner = v.createPrintDocumentAdapter(job)
                val manager = activity.getSystemService(Activity.PRINT_SERVICE) as PrintManager
                manager.print(job, Finishing(inner) { finish() }, PrintAttributes.Builder()
                    .setMediaSize(PrintAttributes.MediaSize.ISO_A4)
                    .build())
                result.success(true)
            }
        }
        web.loadDataWithBaseURL(null, String(page, Charsets.UTF_8), "text/html", "utf-8", null)
    }

    private fun finish() {
        val web = view ?: return
        view = null
        web.stopLoading()
        web.loadUrl("about:blank")
        web.clearHistory()
        web.clearCache(true)
        web.destroy()
    }

    /** Passes everything to [inner] and cleans up once the job is over. */
    private class Finishing(
        private val inner: PrintDocumentAdapter,
        private val done: () -> Unit,
    ) : PrintDocumentAdapter() {
        override fun onStart() = inner.onStart()

        override fun onLayout(
            old: PrintAttributes?,
            new: PrintAttributes,
            cancel: CancellationSignal?,
            callback: LayoutResultCallback,
            extras: Bundle?,
        ) = inner.onLayout(old, new, cancel, callback, extras)

        override fun onWrite(
            pages: Array<out PageRange>,
            destination: ParcelFileDescriptor,
            cancel: CancellationSignal?,
            callback: WriteResultCallback,
        ) = inner.onWrite(pages, destination, cancel, callback)

        override fun onFinish() {
            inner.onFinish()
            done()
        }
    }
}
