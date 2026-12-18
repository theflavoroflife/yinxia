package com.yinxia.yinxia

import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.min

/**
 * Android 原生零增重音频转码器（MediaExtractor + MediaCodec + MediaMuxer）：
 * 将 FLAC / WAV / MP3 等音频直接经系统硬件/原生编解码器转成 AAC-LC（.m4a），
 * 不需要向 APK 塞入 FFmpeg 二进制文件。
 */
internal object AudioTranscoder {

    private const val TIMEOUT_US = 10_000L
    private const val MIME_AAC = MediaFormat.MIMETYPE_AUDIO_AAC

    fun transcodeToAac(inputPath: String, outputPath: String, bitrate: Int = 192_000) {
        val inputFile = File(inputPath)
        if (!inputFile.exists() || !inputFile.isFile) {
            throw IllegalArgumentException("输入音频文件不存在：$inputPath")
        }
        val outputFile = File(outputPath)
        outputFile.parentFile?.mkdirs()
        if (outputFile.exists()) outputFile.delete()

        val extractor = MediaExtractor()
        var decoder: MediaCodec? = null
        var encoder: MediaCodec? = null
        var muxer: MediaMuxer? = null
        var muxerStarted = false
        var success = false

        try {
            extractor.setDataSource(inputPath)
            var audioTrackIndex = -1
            var inputFormat: MediaFormat? = null
            for (i in 0 until extractor.trackCount) {
                val fmt = extractor.getTrackFormat(i)
                val mime = fmt.getString(MediaFormat.KEY_MIME) ?: continue
                if (mime.startsWith("audio/")) {
                    audioTrackIndex = i
                    inputFormat = fmt
                    break
                }
            }
            if (audioTrackIndex < 0 || inputFormat == null) {
                throw IllegalStateException("未在文件中找到音频轨")
            }

            extractor.selectTrack(audioTrackIndex)
            val inputMime = inputFormat.getString(MediaFormat.KEY_MIME)!!
            val dec = MediaCodec.createDecoderByType(inputMime)
            decoder = dec
            dec.configure(inputFormat, null, null, 0)
            dec.start()

            var sampleRate = inputFormat.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            var channelCount = inputFormat.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
            var pcmEncoding = AudioFormat.ENCODING_PCM_16BIT

            var enc: MediaCodec? = null
            var mux: MediaMuxer? = null
            var muxTrackIndex = -1
            var targetSampleRate = clampSampleRate(sampleRate)
            var targetChannels = channelCount.coerceIn(1, 2)
            var encodedFrames = 0L

            fun ensureEncoderStarted() {
                if (enc != null) return
                targetSampleRate = clampSampleRate(sampleRate)
                targetChannels = channelCount.coerceIn(1, 2)
                val encFormat = MediaFormat.createAudioFormat(
                    MIME_AAC,
                    targetSampleRate,
                    targetChannels,
                )
                encFormat.setInteger(
                    MediaFormat.KEY_AAC_PROFILE,
                    MediaCodecInfo.CodecProfileLevel.AACObjectLC,
                )
                encFormat.setInteger(MediaFormat.KEY_BIT_RATE, bitrate)
                encFormat.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 256 * 1024)

                val createdEnc = MediaCodec.createEncoderByType(MIME_AAC)
                createdEnc.configure(encFormat, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                createdEnc.start()
                enc = createdEnc
                encoder = createdEnc

                val createdMux = MediaMuxer(outputPath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
                mux = createdMux
                muxer = createdMux
            }

            val encInfo = MediaCodec.BufferInfo()
            fun drainEncoder(endOfStream: Boolean) {
                val activeEnc = enc ?: return
                if (endOfStream) {
                    val inIdx = activeEnc.dequeueInputBuffer(TIMEOUT_US * 10)
                    if (inIdx >= 0) {
                        val ptsUs = (encodedFrames * 1_000_000L) / targetSampleRate
                        activeEnc.queueInputBuffer(
                            inIdx,
                            0,
                            0,
                            ptsUs,
                            MediaCodec.BUFFER_FLAG_END_OF_STREAM,
                        )
                    }
                }
                while (true) {
                    val outIdx = activeEnc.dequeueOutputBuffer(encInfo, TIMEOUT_US)
                    when {
                        outIdx == MediaCodec.INFO_TRY_AGAIN_LATER -> {
                            if (!endOfStream) break
                        }
                        outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                            val activeMux = mux!!
                            if (!muxerStarted) {
                                muxTrackIndex = activeMux.addTrack(activeEnc.outputFormat)
                                activeMux.start()
                                muxerStarted = true
                            }
                        }
                        outIdx >= 0 -> {
                            val outBuf = activeEnc.getOutputBuffer(outIdx)
                            if (outBuf != null &&
                                encInfo.size > 0 &&
                                (encInfo.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0 &&
                                muxerStarted
                            ) {
                                outBuf.position(encInfo.offset)
                                outBuf.limit(encInfo.offset + encInfo.size)
                                mux!!.writeSampleData(muxTrackIndex, outBuf, encInfo)
                            }
                            activeEnc.releaseOutputBuffer(outIdx, false)
                            if ((encInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                                break
                            }
                        }
                    }
                }
            }

            fun feedPcmToEncoder(pcm16: ByteArray) {
                if (pcm16.isEmpty()) return
                ensureEncoderStarted()
                val activeEnc = enc!!
                var offset = 0
                while (offset < pcm16.size) {
                    val inIdx = activeEnc.dequeueInputBuffer(TIMEOUT_US)
                    if (inIdx >= 0) {
                        val inBuf = activeEnc.getInputBuffer(inIdx)!!
                        inBuf.clear()
                        val toCopy = min(inBuf.remaining(), pcm16.size - offset)
                        inBuf.put(pcm16, offset, toCopy)
                        val ptsUs = (encodedFrames * 1_000_000L) / targetSampleRate
                        val frameBytes = targetChannels * 2
                        encodedFrames += (toCopy / frameBytes).toLong()
                        activeEnc.queueInputBuffer(inIdx, 0, toCopy, ptsUs, 0)
                        offset += toCopy
                    }
                    drainEncoder(false)
                }
            }

            val decInfo = MediaCodec.BufferInfo()
            var extractorDone = false
            var decoderDone = false

            while (!decoderDone) {
                if (!extractorDone) {
                    val inIdx = dec.dequeueInputBuffer(TIMEOUT_US)
                    if (inIdx >= 0) {
                        val inBuf = dec.getInputBuffer(inIdx)!!
                        val sampleSize = extractor.readSampleData(inBuf, 0)
                        if (sampleSize < 0) {
                            dec.queueInputBuffer(
                                inIdx,
                                0,
                                0,
                                0,
                                MediaCodec.BUFFER_FLAG_END_OF_STREAM,
                            )
                            extractorDone = true
                        } else {
                            dec.queueInputBuffer(
                                inIdx,
                                0,
                                sampleSize,
                                extractor.sampleTime,
                                0,
                            )
                            extractor.advance()
                        }
                    }
                }

                val outIdx = dec.dequeueOutputBuffer(decInfo, TIMEOUT_US)
                when {
                    outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        val fmt = dec.outputFormat
                        if (fmt.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                            sampleRate = fmt.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                        }
                        if (fmt.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                            channelCount = fmt.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                        }
                        if (fmt.containsKey(MediaFormat.KEY_PCM_ENCODING)) {
                            pcmEncoding = fmt.getInteger(MediaFormat.KEY_PCM_ENCODING)
                        }
                    }
                    outIdx >= 0 -> {
                        val outBuf = dec.getOutputBuffer(outIdx)
                        if (outBuf != null && decInfo.size > 0) {
                            outBuf.position(decInfo.offset)
                            outBuf.limit(decInfo.offset + decInfo.size)
                            val pcm16 = normalizePcm16(
                                src = outBuf,
                                size = decInfo.size,
                                pcmEncoding = pcmEncoding,
                                srcSampleRate = sampleRate,
                                srcChannels = channelCount,
                                dstSampleRate = clampSampleRate(sampleRate),
                                dstChannels = channelCount.coerceIn(1, 2),
                            )
                            feedPcmToEncoder(pcm16)
                        }
                        dec.releaseOutputBuffer(outIdx, false)
                        if ((decInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                            decoderDone = true
                        }
                    }
                }
            }

            if (enc == null) {
                throw IllegalStateException("解码未产生任何音频数据")
            }
            drainEncoder(true)
            success = muxerStarted && outputFile.exists() && outputFile.length() > 0
            if (!success) {
                throw IllegalStateException("编码完成但未生成有效输出文件")
            }
        } finally {
            try {
                decoder?.stop()
            } catch (_: Exception) {
            }
            try {
                decoder?.release()
            } catch (_: Exception) {
            }
            try {
                encoder?.stop()
            } catch (_: Exception) {
            }
            try {
                encoder?.release()
            } catch (_: Exception) {
            }
            try {
                if (muxerStarted) muxer?.stop()
            } catch (_: Exception) {
            }
            try {
                muxer?.release()
            } catch (_: Exception) {
            }
            try {
                extractor.release()
            } catch (_: Exception) {
            }
            if (!success) {
                outputFile.delete()
            }
        }
    }

    /** AAC-LC 最高常用 48 kHz；96/192 kHz 降采样到 48 kHz，88.2/176.4 kHz 降到 44.1 kHz。 */
    private fun clampSampleRate(rate: Int): Int {
        if (rate <= 48_000) return rate
        return if (rate % 44_100 == 0) 44_100 else 48_000
    }

    /**
     * 将解码器输出的 PCM 规整为 16-bit Little-Endian、目标声道数与目标采样率：
     * 常规 16-bit 44.1/48 kHz 立体声零计算直拷，Hi-Res 24-bit/float/96 kHz 自动转换。
     */
    private fun normalizePcm16(
        src: ByteBuffer,
        size: Int,
        pcmEncoding: Int,
        srcSampleRate: Int,
        srcChannels: Int,
        dstSampleRate: Int,
        dstChannels: Int,
    ): ByteArray {
        if (pcmEncoding == AudioFormat.ENCODING_PCM_16BIT &&
            srcSampleRate == dstSampleRate &&
            srcChannels == dstChannels
        ) {
            val copy = ByteArray(size)
            src.get(copy)
            return copy
        }

        val raw = ByteArray(size)
        src.get(raw)
        val bb = ByteBuffer.wrap(raw).order(ByteOrder.LITTLE_ENDIAN)

        val bytesPerSample = when (pcmEncoding) {
            AudioFormat.ENCODING_PCM_FLOAT -> 4
            AudioFormat.ENCODING_PCM_8BIT -> 1
            else -> 2
        }
        val frameSize = bytesPerSample * srcChannels
        if (frameSize <= 0) return ByteArray(0)
        val srcFrames = size / frameSize
        if (srcFrames <= 0) return ByteArray(0)

        fun readSample(frame: Int, ch: Int): Int {
            val pos = frame * frameSize + ch * bytesPerSample
            return when (pcmEncoding) {
                AudioFormat.ENCODING_PCM_FLOAT -> {
                    val f = bb.getFloat(pos).coerceIn(-1.0f, 1.0f)
                    (f * 32767f).toInt()
                }
                AudioFormat.ENCODING_PCM_8BIT -> {
                    ((raw[pos].toInt() and 0xFF) - 128) shl 8
                }
                else -> bb.getShort(pos).toInt()
            }
        }

        val dstFrames = if (srcSampleRate == dstSampleRate) {
            srcFrames
        } else {
            ((srcFrames.toLong() * dstSampleRate) / srcSampleRate).toInt().coerceAtLeast(1)
        }
        val out = ByteArray(dstFrames * dstChannels * 2)
        val outBb = ByteBuffer.wrap(out).order(ByteOrder.LITTLE_ENDIAN)
        val ratio = srcSampleRate.toDouble() / dstSampleRate.toDouble()

        for (df in 0 until dstFrames) {
            val sf = min(srcFrames - 1, (df * ratio).toInt())
            for (ch in 0 until dstChannels) {
                val sample = if (ch < srcChannels) {
                    readSample(sf, ch)
                } else {
                    readSample(sf, 0)
                }
                outBb.putShort(sample.coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt()).toShort())
            }
        }
        return out
    }
}
