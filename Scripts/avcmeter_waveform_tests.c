#include "../Vendor/AVCMeterKit/Stream DSP - Waveform/PCMInputStream.c"
#include "../Vendor/AVCMeterKit/Stream DSP - Waveform/PCMRingBuffer.c"
#include <assert.h>

static void verifySamples(float **planes, UInt32 frames, UInt32 channels, void *context) {
    UInt32 *received = context;
    assert(frames > 0 && frames <= WAVEFORM_FRAMES && channels == 2);
    for (UInt32 frame = 0; frame < frames; ++frame) {
        float sample = *received + frame;
        assert(planes[0][frame] == sample && planes[1][frame] == -sample);
    }
    *received += frames;
}

static void verifyLayout(PCMInputStream *stream, UInt32 frames, UInt32 planes) {
    AudioBufferList *input = calloc(1, sizeof(AudioBufferList) + sizeof(AudioBuffer));
    input->mNumberBuffers = planes;
    for (UInt32 plane = 0; plane < planes; ++plane) {
        UInt32 channels = 2 / planes;
        float *data = calloc(frames * channels, sizeof(float));
        for (UInt32 frame = 0; frame < frames; ++frame) {
            for (UInt32 lane = 0; lane < channels; ++lane) {
                data[frame * channels + lane] = (plane || lane) ? -(float)frame : (float)frame;
            }
        }
        input->mBuffers[plane] = (AudioBuffer){channels, frames * channels * sizeof(float), data};
    }

    UInt32 received = 0;
    stream->callbackContext = &received;
    PCMIOProc(0, NULL, input, NULL, NULL, NULL, stream);
    assert(received == frames);
    float output[4096];
    int available = frames > 4096 ? 4096 : (int)frames;
    for (int channel = 0; channel < 2; ++channel) {
        assert(getSingleChannelFillLevel(stream->ringBuffer, channel) == available);
        assert(PCMInputStream_ReadChannel(stream, output, 4096, channel) == available);
        assert(PCMInputStream_ReadChannel(stream, output, 4096, channel) == 0);
        for (int frame = 0; frame < available; ++frame) {
            assert(output[frame] == (channel ? -1.f : 1.f) * (frames - available + frame));
        }
        assert(stream->peak[channel] == frames - 1);
    }
    for (UInt32 plane = 0; plane < planes; ++plane) free(input->mBuffers[plane].mData);
    free(input);
    stream->callbackContext = NULL;
}

int main(void) {
    PCMInputStream stream = {0};
    pthread_mutex_init(&stream.lock, NULL);
    stream.waveformBuffer = calloc(MAX_CHANNELS, sizeof(float *));
    for (int channel = 0; channel < 2; ++channel) {
        stream.waveformBuffer[channel] = calloc(WAVEFORM_FRAMES, sizeof(float));
    }
    stream.ringBuffer = createPCMRingBuffer(4096, 2);
    stream.pcmCallback = verifySamples;
    const UInt32 sizes[] = {1, 256, 2048, 2049, 4096, 8193};
    for (size_t index = 0; index < sizeof(sizes) / sizeof(sizes[0]); ++index) {
        verifyLayout(&stream, sizes[index], 1);
        verifyLayout(&stream, sizes[index], 2);
    }
    UInt32 received = 0;
    stream.callbackContext = &received;
    AudioBufferList input = {0};
    PCMIOProc(0, NULL, &input, NULL, NULL, NULL, &stream);
    input.mNumberBuffers = 1;
    input.mBuffers[0] = (AudioBuffer){2, 8, NULL};
    PCMIOProc(0, NULL, &input, NULL, NULL, NULL, &stream);
    input.mBuffers[0] = (AudioBuffer){MAX_CHANNELS + 1, 1024, &received};
    PCMIOProc(0, NULL, &input, NULL, NULL, NULL, &stream);
    assert(received == 0);
    PCMInputStream_FreeBuffers(&stream);
    pthread_mutex_destroy(&stream.lock);
    puts("Waveform buffer tests passed");
}
