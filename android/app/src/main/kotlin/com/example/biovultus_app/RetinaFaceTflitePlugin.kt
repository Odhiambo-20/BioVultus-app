package com.example.biovultus_app

import android.content.Context
import android.os.SystemClock
import android.util.Log
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import org.tensorflow.lite.Interpreter
import org.tensorflow.lite.gpu.CompatibilityList
import org.tensorflow.lite.gpu.GpuDelegate

private data class BPrior(val x: Float, val y: Float, val w: Float, val h: Float)
private data class BFace(val l: Double, val t: Double, val r: Double, val b: Double,
    val rl: Double, val rt: Double, val rr: Double, val rb: Double,
    val confidence: Double, val landmarks: DoubleArray)
private data class BSession(
    val interpreter: Interpreter, val delegate: GpuDelegate?, val provider: String,
    val input: ByteBuffer, val outputs: List<ByteBuffer>, val priors: List<BPrior>,
    var closed: Boolean = false,
)

/** BioVultus RetinaFace bridge. The channel handler runs on Flutter's background
 * task queue; the interpreter is persistent and GPU-first with CPU fallback. */
class RetinaFaceTflitePlugin(private val context: Context) {
    private val sessions = ConcurrentHashMap<String, BSession>()
    private val prewarmed = ConcurrentHashMap<String, BSession>()
    private val channelName = "com.example.biovultus_app/tflite_image"

    fun register(engine: FlutterEngine) {
        val queue = engine.dartExecutor.binaryMessenger.makeBackgroundTaskQueue()
        MethodChannel(engine.dartExecutor.binaryMessenger, channelName,
            io.flutter.plugin.common.StandardMethodCodec.INSTANCE, queue)
            .setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "prewarmRetinaFace" -> {
                            val asset = requireNotNull(call.argument<String>("asset"))
                            val threads = threads(call.argument<Int>("threads"))
                            if (prewarmed[asset] == null) {
                                val created = create(mapAsset(asset), threads)
                                prewarmed.putIfAbsent(asset, created)?.let(::close)
                            }
                            result.success(null)
                        }
                        "createRetinaFaceSession" -> {
                            val asset = requireNotNull(call.argument<String>("asset"))
                            val created = prewarmed.remove(asset)
                                ?: create(mapAsset(asset), threads(call.argument<Int>("threads")))
                            val id = UUID.randomUUID().toString()
                            sessions[id] = created
                            result.success(mapOf("sessionId" to id, "executionProvider" to created.provider))
                        }
                        "runBgr" -> result.success(run(call.arguments as Map<*, *>))
                        "closeSession" -> {
                            call.argument<String>("sessionId")?.let { sessions.remove(it)?.let(::close) }
                            result.success(null)
                        }
                        else -> result.notImplemented()
                    }
                } catch (e: Throwable) {
                    Log.e("BioVultusLiteRT", "${call.method} failed", e)
                    result.error("NATIVE_TFLITE_ERROR", e.message, e.stackTraceToString())
                }
            }
    }

    private fun threads(value: Int?) = (value ?: 4).coerceAtLeast(1)
        .coerceAtMost(Runtime.getRuntime().availableProcessors().coerceAtLeast(1))

    private fun mapAsset(asset: String): ByteBuffer {
        val key = FlutterInjector.instance().flutterLoader().getLookupKeyForAsset(asset)
        try {
            context.assets.openFd(key).use { d ->
                FileInputStream(d.fileDescriptor).channel.use { c ->
                    return c.map(java.nio.channels.FileChannel.MapMode.READ_ONLY, d.startOffset, d.length)
                        .order(ByteOrder.nativeOrder())
                }
            }
        } catch (_: Throwable) {
            val file = File(context.cacheDir, "biovultus_${asset.substringAfterLast('/')}")
            if (!file.exists() || file.length() == 0L)
                context.assets.open(key).use { input -> file.outputStream().use(input::copyTo) }
            FileInputStream(file).channel.use { c ->
                return c.map(java.nio.channels.FileChannel.MapMode.READ_ONLY, 0, c.size())
                    .order(ByteOrder.nativeOrder())
            }
        }
    }

    private fun create(model: ByteBuffer, threadCount: Int): BSession {
        var delegate: GpuDelegate? = null
        val options = Interpreter.Options()
        var provider = "cpu"
        try {
            val compatibility = CompatibilityList()
            if (compatibility.isDelegateSupportedOnThisDevice) {
                delegate = GpuDelegate(compatibility.bestOptionsForThisDevice)
                options.addDelegate(delegate)
                provider = "gpu"
                Log.i("BioVultusLiteRT", "RetinaFace provider=gpu")
            } else {
                options.setNumThreads(threadCount)
                Log.i("BioVultusLiteRT", "RetinaFace provider=cpu threads=$threadCount")
            }
            val interpreter = Interpreter(model, options)
            interpreter.allocateTensors()
            val input = interpreter.getInputTensor(0)
            require(input.numBytes() == 640 * 640 * 3 * 4) { "Unexpected RetinaFace input" }
            val outputs = (0 until interpreter.outputTensorCount).map {
                ByteBuffer.allocateDirect(interpreter.getOutputTensor(it).numBytes()).order(ByteOrder.nativeOrder())
            }
            require(outputs.size == 3) { "Unexpected RetinaFace output count ${outputs.size}" }
            return BSession(interpreter, delegate, provider,
                ByteBuffer.allocateDirect(input.numBytes()).order(ByteOrder.nativeOrder()), outputs, priors())
        } catch (e: Throwable) {
            delegate?.close()
            if (provider == "gpu") {
                Log.w("BioVultusLiteRT", "GPU initialization failed; retrying CPU", e)
                val cpu = Interpreter.Options().apply { setNumThreads(threadCount) }
                val interpreter = Interpreter(model, cpu)
                interpreter.allocateTensors()
                val input = interpreter.getInputTensor(0)
                val outputs = (0 until interpreter.outputTensorCount).map {
                    ByteBuffer.allocateDirect(interpreter.getOutputTensor(it).numBytes()).order(ByteOrder.nativeOrder())
                }
                return BSession(interpreter, null, "cpu", ByteBuffer.allocateDirect(input.numBytes()).order(ByteOrder.nativeOrder()), outputs, priors())
            }
            throw e
        }
    }

    private fun run(args: Map<*, *>): Map<String, Any> {
        val session = requireNotNull(sessions[args["sessionId"] as String]) { "Session is closed" }
        val bytes = args["bgr"] as ByteArray
        require((args["width"] as Number).toInt() == 640 && (args["height"] as Number).toInt() == 640 && bytes.size == 640 * 640 * 3)
        val start = SystemClock.elapsedRealtimeNanos()
        synchronized(session) {
            session.input.clear()
            val f = session.input.asFloatBuffer()
            for (p in 0 until 640 * 640) { val o = p * 3; f.put((bytes[o].toInt() and 255) - 104f); f.put((bytes[o+1].toInt() and 255) - 117f); f.put((bytes[o+2].toInt() and 255) - 123f) }
            session.input.position(0)
            session.outputs.forEach { it.clear() }
            val invoke = SystemClock.elapsedRealtimeNanos()
            session.interpreter.runForMultipleInputsOutputs(arrayOf(session.input), session.outputs.indices.associateWith { session.outputs[it] })
            val invokeMs = (SystemClock.elapsedRealtimeNanos() - invoke) / 1_000_000.0
            val faces = decode(session)
            return mapOf("faces" to faces, "executionProvider" to session.provider,
                "nativeTotalMs" to ((SystemClock.elapsedRealtimeNanos() - start) / 1_000_000.0), "invokeMs" to invokeMs)
        }
    }

    private fun decode(s: BSession): List<Map<String, Any>> {
        val loc = s.outputs[0].duplicate().order(ByteOrder.nativeOrder()).apply { clear() }.asFloatBuffer()
        val score = s.outputs[1].duplicate().order(ByteOrder.nativeOrder()).apply { clear() }.asFloatBuffer()
        val lm = s.outputs[2].duplicate().order(ByteOrder.nativeOrder()).apply { clear() }.asFloatBuffer()
        val all = ArrayList<BFace>()
        val count = minOf(s.priors.size, loc.capacity()/4, score.capacity()/2)
        for (i in 0 until count) {
            val conf = score.get(i*2+1).toDouble(); if (conf < .60) continue
            val p = s.priors[i]; val o=i*4
            val cx=p.x+loc.get(o)*.1f*p.w; val cy=p.y+loc.get(o+1)*.1f*p.h
            val w=p.w*kotlin.math.exp(loc.get(o+2)*.2f); val h=p.h*kotlin.math.exp(loc.get(o+3)*.2f)
            val l=(cx-w/2)*640.0; val t=(cy-h/2)*640.0; val r=(cx+w/2)*640.0; val b=(cy+h/2)*640.0
            val points=DoubleArray(10); for (j in 0 until 5) { points[j*2]=((p.x+lm.get(i*10+j*2)*.1f*p.w)*640f).toDouble(); points[j*2+1]=((p.y+lm.get(i*10+j*2+1)*.1f*p.h)*640f).toDouble() }
            all += BFace(l.coerceIn(0.0,640.0),t.coerceIn(0.0,640.0),r.coerceIn(0.0,640.0),b.coerceIn(0.0,640.0),l,t,r,b,conf,points)
        }
        all.sortByDescending { it.confidence }; val selected=ArrayList<BFace>()
        for (f in all) if (selected.all { iou(f,it) <= .40 }) selected += f
        return selected.map { f -> mapOf("left" to f.l,"top" to f.t,"right" to f.r,"bottom" to f.b,"rawLeft" to f.rl,"rawTop" to f.rt,"rawRight" to f.rr,"rawBottom" to f.rb,"confidence" to f.confidence,"landmarks" to f.landmarks.toList()) }
    }

    private fun iou(a:BFace,b:BFace):Double { val w=(minOf(a.r,b.r)-maxOf(a.l,b.l)).coerceAtLeast(0.0); val h=(minOf(a.b,b.b)-maxOf(a.t,b.t)).coerceAtLeast(0.0); val inter=w*h; val union=(a.r-a.l)*(a.b-a.t)+(b.r-b.l)*(b.b-b.t)-inter; return if(union<=0) 0.0 else inter/union }
    private fun priors():List<BPrior> { val out=ArrayList<BPrior>(16800); val steps=intArrayOf(8,16,32); val sizes=arrayOf(intArrayOf(16,32),intArrayOf(64,128),intArrayOf(256,512)); for(k in steps.indices){val step=steps[k]; val fs=(640+step-1)/step; for(y in 0 until fs) for(x in 0 until fs) for(ms in sizes[k]) out+=BPrior((x+.5f)*step/640f,(y+.5f)*step/640f,ms/640f,ms/640f)}; return out }
    private fun close(s:BSession) { synchronized(s) { if(!s.closed){s.closed=true;s.interpreter.close();s.delegate?.close()} } }
}
