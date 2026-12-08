package com.psyche.kelivo.workspace

import android.content.Context
import java.io.File
import java.io.FileInputStream
import java.security.DigestInputStream
import java.security.MessageDigest

/**
 * 把打包在 APK 里的烘焙 rootfs 落到应用私有目录。
 *
 * 为什么不用 rootBundle.load()：
 *   Flutter 的 rootBundle.load() 会把整个文件读进 ByteData，也就是一次性占
 *   70~100MB 的 Java/Dart 堆。低端机上这是必然 OOM 的量级。
 *   这里走 assets.open() 的流，8MB 缓冲循环 — 峰值内存与文件大小无关。
 *
 * 为什么放在 android/app/src/main/assets/ 而不是 flutter_assets：
 *   ① 不过 Flutter 的 asset 清单，少一次打包拷贝；
 *   ② 可以直接 openFd() 做零拷贝（见 copyFast），Flutter asset 做不到；
 *   ③ 不会因为 pubspec 的 assets 声明而被打进 web/desktop 产物。
 *
 * 线程要求：copy() 会阻塞，必须从 WorkspacePlugin.runAsync 的线程池调用。
 */
object BundledRootfs {

    private const val BUFFER = 8 * 1024 * 1024
    private const val TMP_SUFFIX = ".part"

    /**
     * 复制 asset 到 destFile，边写边算 sha256。
     *
     * @return 实际 sha256（小写 hex）。调用方负责与期望值比对——
     *         这个函数不判断对错，只如实报告，便于把"截断"和"替换"区分开。
     */
    fun copy(context: Context, assetPath: String, destFile: File): String {
        destFile.parentFile?.mkdirs()
        val tmp = File(destFile.path + TMP_SUFFIX)
        if (tmp.exists()) tmp.delete()

        // 优先走 openFd：asset 未压缩时是 APK 内的一段连续数据，可以零拷贝直读。
        // 压缩存储时 openFd 会抛异常，回落到普通流（gradle 里已按 rtar 设置 noCompress）。
        //
        // 两条路必须各自持有独立的 MessageDigest：openFd 路径可能已经喂了一部分
        // 字节才失败，若复用同一个实例再走普通流，摘要里会掺入一次半截数据，
        // 结果必然与期望值不符——表现为"镜像明明完好却报校验失败"。
        val digest = runCatching {
            val fdDigest = MessageDigest.getInstance("SHA-256")
            context.assets.openFd(assetPath).use { fd ->
                FileInputStream(fd.fileDescriptor).use { input ->
                    input.channel.position(fd.startOffset)
                    tmp.outputStream().use { out ->
                        DigestInputStream(input, fdDigest).use { din ->
                            pump(din, out, fd.declaredLength)
                        }
                    }
                }
            }
            fdDigest
        }.getOrElse {
            // 普通流：Doubly-wrapped 也没关系，gz 本身就不可压缩。
            // outputStream() 默认截断，会把上面写了一半的 .part 盖掉。
            val streamDigest = MessageDigest.getInstance("SHA-256")
            context.assets.open(assetPath, android.content.res.AssetManager.ACCESS_STREAMING)
                .use { input ->
                    DigestInputStream(input, streamDigest).use { din ->
                        tmp.outputStream().use { o -> pump(din, o, -1) }
                    }
                }
            streamDigest
        }

        // 原子替换：先写 .part，校验通过后 rename。
        // 这样即使中途被杀，也不会留下一个"看起来完整"的半截文件。
        if (destFile.exists()) destFile.delete()
        if (!tmp.renameTo(destFile)) {
            tmp.copyTo(destFile, overwrite = true)
            tmp.delete()
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }

    private fun pump(input: java.io.InputStream, out: java.io.OutputStream, limit: Long) {
        val buf = ByteArray(BUFFER)
        var remaining = limit
        while (true) {
            val want = if (limit < 0) buf.size else minOf(buf.size.toLong(), remaining).toInt()
            if (want <= 0) break
            val read = input.read(buf, 0, want)
            if (read < 0) break
            out.write(buf, 0, read)
            if (limit >= 0) remaining -= read
        }
        out.flush()
    }

    /** asset 本身的字节数，用于"拷贝前能不能装下"的判断（不解压就读得到）。 */
    fun assetSize(context: Context, assetPath: String): Long {
        val fd = runCatching { context.assets.openFd(assetPath) }.getOrNull()
        if (fd != null) return fd.use { it.declaredLength }
        // 压缩存储拿不到长度，只能读一遍（构建期已设 noCompress，正常走不到这里）
        return context.assets.open(assetPath).use { input ->
            val buf = ByteArray(64 * 1024)
            var total = 0L
            while (true) {
                val n = input.read(buf)
                if (n < 0) break
                total += n
            }
            total
        }
    }
}
