// Time one BGRA -> H.264 -> BGRA round trip at a time. No fixture I/O inside the timer.
#include <libavcodec/avcodec.h>
#include <libavutil/opt.h>
#include <libswscale/swscale.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

static void check(int result, const char *step) {
    if (result < 0) {
        fprintf(stderr, "%s failed (%s)\n", step, av_err2str(result));
        exit(1);
    }
}

static void require(int ok, const char *reason) {
    if (!ok) { fprintf(stderr, "%s\n", reason); exit(1); }
}

static AVFrame *image(int width, int height, enum AVPixelFormat format) {
    AVFrame *f = av_frame_alloc();
    require(f != NULL, "Frame allocation failed");
    f->width = width;
    f->height = height;
    f->format = format;
    check(av_frame_get_buffer(f, 32), "Allocate image");
    return f;
}

static int compare(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

int main(int argc, char **argv) {
    require(argc == 5, "Expected workload, width, height and frame count");
    int width = atoi(argv[2]), height = atoi(argv[3]), count = atoi(argv[4]);
    require(((width == 1920 && height == 1080) || (width == 3840 && height == 2160))
            && count > 0 && count <= 901, "Unexpected fixture dimensions or count");
    av_log_set_level(AV_LOG_ERROR);
    const AVCodec *x264 = avcodec_find_encoder_by_name("libx264");
    const AVCodec *h264 = avcodec_find_decoder_by_name("h264");
    require(x264 && h264, "Need libx264 and the FFmpeg H.264 decoder");
    AVCodecContext *encoder = avcodec_alloc_context3(x264), *decoder = avcodec_alloc_context3(h264);
    require(encoder && decoder, "Cannot allocate codec contexts");
    encoder->width = width;
    encoder->height = height;
    encoder->pix_fmt = AV_PIX_FMT_YUV420P;
    encoder->time_base = (AVRational){1, 30};
    encoder->framerate = (AVRational){30, 1};
    encoder->bit_rate = 8000000;
    encoder->gop_size = 60;
    check(av_opt_set(encoder->priv_data, "preset", "veryfast", 0), "Select preset");
    check(av_opt_set(encoder->priv_data, "tune", "zerolatency", 0), "Disable lookahead");
    decoder->thread_count = 1;
    check(avcodec_open2(encoder, x264, NULL), "Open encoder");
    check(avcodec_open2(decoder, h264, NULL), "Open decoder");
    struct SwsContext *yuv = sws_getContext(width, height, AV_PIX_FMT_BGRA, width, height,
                                            AV_PIX_FMT_YUV420P, SWS_BICUBIC, NULL, NULL, NULL);
    struct SwsContext *rgb = sws_getContext(width, height, AV_PIX_FMT_YUV420P, width, height,
                                            AV_PIX_FMT_BGRA, SWS_BICUBIC, NULL, NULL, NULL);
    AVFrame *bgra = image(width, height, AV_PIX_FMT_BGRA);
    AVFrame *input = image(width, height, AV_PIX_FMT_YUV420P), *output = av_frame_alloc();
    AVPacket *packet = av_packet_alloc();
    require(yuv && rgb && output && packet, "Cannot allocate conversion buffers");
    double timings[901], total = 0;
    long long bytes = 0;
    for (int i = 0; i < count; i++) {
        for (int row = 0; row < height; row++) {
            require(fread(bgra->data[0] + row * bgra->linesize[0], width * 4, 1, stdin) == 1,
                    "Truncated fixture");
        }
        uint64_t start = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
        check(av_frame_make_writable(input), "Prepare frame");
        check(sws_scale_frame(yuv, input, bgra), "Convert BGRA to YUV");
        input->pts = i;
        check(avcodec_send_frame(encoder, input), "Submit frame");
        check(avcodec_receive_packet(encoder, packet), "Receive low-delay packet");
        require(packet->pts == i && packet->size > 0, "Missing or reordered packet");
        bytes += packet->size;
        check(avcodec_send_packet(decoder, packet), "Submit packet");
        check(avcodec_receive_frame(decoder, output), "Receive decoded image");
        require(output->pts == i && output->width == width && output->height == height
                && output->format == AV_PIX_FMT_YUV420P, "Unexpected decoded image");
        check(sws_scale_frame(rgb, bgra, output), "Convert YUV to BGRA");
        timings[i] = (clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - start) / 1e6;
        total += timings[i];
        av_packet_unref(packet);
        av_frame_unref(output);
    }
    require(getchar() == EOF && !ferror(stdin), "Unexpected extra data or read error");
    qsort(timings, count, sizeof(double), compare);
    printf("%s,%dx%d,%d,%lld,%.3f,%.3f\n", argv[1], width, height, count, bytes,
           total / count, timings[(count * 95 + 99) / 100 - 1]);
    sws_freeContext(rgb);
    sws_freeContext(yuv);
    av_frame_free(&bgra);
    av_frame_free(&input);
    av_frame_free(&output);
    av_packet_free(&packet);
    avcodec_free_context(&decoder);
    avcodec_free_context(&encoder);
    return 0;
}
