#include "PCMInputStream.h"
#include "PCMRingBuffer.h"
#include <CoreAudio/CoreAudio.h>
#include <pthread.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

// PCMInputStream.c
// Handles setup and real-time streaming of audio input data via HAL.
// Converts interleaved float PCM input from CoreAudio into per-channel buffers.
// Feeds waveform buffers and ring buffers for downstream use (e.g., metering and waveform display).

#define MAX_CHANNELS 64
#define WAVEFORM_FRAMES 2048

static void PCMInputStream_FreeBuffers(PCMInputStream* stream) {
    if (!stream) return;

    if (stream->ringBuffer) {
        destroyPCMRingBuffer(stream->ringBuffer);
        stream->ringBuffer = NULL;
    }

    if (stream->waveformBuffer) {
        for (int i = 0; i < MAX_CHANNELS; ++i) {
            if (stream->waveformBuffer[i]) {
                free(stream->waveformBuffer[i]);
                stream->waveformBuffer[i] = NULL;
            }
        }
        free(stream->waveformBuffer);
        stream->waveformBuffer = NULL;
    }

}

static OSStatus PCMIOProc(AudioDeviceID inDevice,
                          const AudioTimeStamp* inNow,
                          const AudioBufferList* inInputData,
                          const AudioTimeStamp* inInputTime,
                          AudioBufferList* outOutputData,
                          const AudioTimeStamp* inOutputTime,
                          void* inClientData)
{
    PCMInputStream* stream = (PCMInputStream*)inClientData;
    if (!stream || !inInputData || !inInputData->mNumberBuffers) return noErr;

    // HAL may deliver interleaved or planar Float32 buffers. Check every plane
    // before reading it, including callbacks during device reconfiguration.
    UInt32 channelCount = 0;
    UInt32 numFrames = UINT32_MAX;
    for (UInt32 i = 0; i < inInputData->mNumberBuffers; ++i) {
        const AudioBuffer* buffer = &inInputData->mBuffers[i];
        UInt32 channels = buffer->mNumberChannels;
        if (!buffer->mData || !channels || channels > MAX_CHANNELS - channelCount) return noErr;
        channelCount += channels;
        UInt32 frames = buffer->mDataByteSize / (sizeof(float) * channels);
        if (frames < numFrames) numFrames = frames;
    }
    if (!numFrames) return noErr;

    float peaks[MAX_CHANNELS] = {0};
    float sums[MAX_CHANNELS] = {0};
    // Reuse the preallocated channel storage even for large HAL quanta. The
    // receiver consumes each chunk synchronously before these arrays are reused.
    for (UInt32 offset = 0; offset < numFrames; offset += WAVEFORM_FRAMES) {
        UInt32 count = numFrames - offset;
        if (count > WAVEFORM_FRAMES) count = WAVEFORM_FRAMES;
        UInt32 ch = 0;
        for (UInt32 i = 0; i < inInputData->mNumberBuffers; ++i) {
            const AudioBuffer* buffer = &inInputData->mBuffers[i];
            UInt32 stride = buffer->mNumberChannels;
            const float* input = (const float*)buffer->mData + offset * stride;
            for (UInt32 lane = 0; lane < stride; ++lane, ++ch) {
                float* output = stream->waveformBuffer[ch];
                for (UInt32 frame = 0; frame < count; ++frame) {
                    float sample = input[frame * stride + lane];
                    output[frame] = sample;
                    peaks[ch] = fmaxf(peaks[ch], fabsf(sample));
                    sums[ch] += sample * sample;
                }
                writeSingleChannelToRingBuffer(stream->ringBuffer, ch, output, count, 1);
            }
        }
        if (stream->pcmCallback) {
            stream->pcmCallback(stream->waveformBuffer, count, channelCount, stream->callbackContext);
        }
    }
    pthread_mutex_lock(&stream->lock);
    for (UInt32 ch = 0; ch < channelCount; ++ch) {
        stream->peak[ch] = peaks[ch];
        stream->rms[ch] = sqrtf(sums[ch] / (float)numFrames);
    }
    pthread_mutex_unlock(&stream->lock);

    return noErr;
}

PCMInputStream* createPCMInputStream(AudioDeviceID deviceID,
                                     void (*callback)(float** samples, UInt32 numFrames, UInt32 channelCount, void* context),
                                     void* context)
{
    // Allocate and initialize the PCMInputStream struct
    PCMInputStream* stream = (PCMInputStream*)malloc(sizeof(PCMInputStream));
    if (!stream) return NULL;

    memset(stream, 0, sizeof(PCMInputStream));
    stream->deviceID = deviceID;
    stream->pcmCallback = callback;
    // fprintf(stderr, "[createPCMInputStream] Stream created for device %u\n", deviceID);
    stream->callbackContext = context;
    pthread_mutex_init(&stream->lock, NULL);

    // Allocate waveform buffer (used by UI or debug tools)
    stream->waveformBuffer = (float**)malloc(sizeof(float*) * MAX_CHANNELS);
    if (!stream->waveformBuffer) {
        // fprintf(stderr, "[createPCMInputStream] Failed to allocate waveformBuffer pointer array\n");
        pthread_mutex_destroy(&stream->lock);
        free(stream);
        return NULL;
    }

    memset(stream->waveformBuffer, 0, sizeof(float*) * MAX_CHANNELS);

    for (int i = 0; i < MAX_CHANNELS; ++i) {
        stream->waveformBuffer[i] = (float*)malloc(sizeof(float) * WAVEFORM_FRAMES);
        if (!stream->waveformBuffer[i]) {
            // fprintf(stderr, "[createPCMInputStream] Failed to allocate waveformBuffer[%d]\n", i);
            PCMInputStream_FreeBuffers(stream);
            pthread_mutex_destroy(&stream->lock);
            free(stream);
            return NULL;
        }
        memset(stream->waveformBuffer[i], 0, sizeof(float) * WAVEFORM_FRAMES);
    }

    // Fetch stream format for input device
    UInt32 size = sizeof(stream->streamFormat);
    if (AudioDeviceGetProperty(deviceID, 0, true, kAudioDevicePropertyStreamFormat, &size, &stream->streamFormat) != noErr ||
        stream->streamFormat.mFormatID != kAudioFormatLinearPCM ||
        !(stream->streamFormat.mFormatFlags & kAudioFormatFlagIsFloat) ||
        stream->streamFormat.mBitsPerChannel != 32) {
        PCMInputStream_FreeBuffers(stream);
        pthread_mutex_destroy(&stream->lock);
        free(stream);
        return NULL;
    }

    // Create ring buffer for persistent per-channel samples
    stream->ringBuffer = createPCMRingBuffer(4096, stream->streamFormat.mChannelsPerFrame);

    // Attach and start input IOProc
    OSStatus err = AudioDeviceCreateIOProcID(deviceID, PCMIOProc, stream, &stream->ioProcID);
    if (err != noErr) {
        PCMInputStream_FreeBuffers(stream);
        pthread_mutex_destroy(&stream->lock);
        free(stream);
        return NULL;
    }

    err = AudioDeviceStart(deviceID, stream->ioProcID);
    if (err != noErr) {
        AudioDeviceDestroyIOProcID(deviceID, stream->ioProcID);
        PCMInputStream_FreeBuffers(stream);
        pthread_mutex_destroy(&stream->lock);
        free(stream);
        return NULL;
    }

    return stream;
}

void destroyPCMInputStream(PCMInputStream* stream)
{
    // Tear down stream and free resources
    if (!stream) return;
    // fprintf(stderr, "[destroyPCMInputStream] Destroying stream for device %u\n", stream->deviceID);
    AudioDeviceStop(stream->deviceID, stream->ioProcID);
    AudioDeviceDestroyIOProcID(stream->deviceID, stream->ioProcID);
    PCMInputStream_FreeBuffers(stream);
    pthread_mutex_destroy(&stream->lock);
    free(stream);
}

void PCMInputStream_Clear(PCMInputStream* stream) {
    if (!stream) return;
    // fprintf(stderr, "[PCMInputStream_Clear] Clear called on stream for device %u\n", stream->deviceID);
    // Future: clear internal buffer
}

int PCMInputStream_Filled(PCMInputStream* stream) {
    if (!stream) return 0;
    // Throttle this log to a single occurrence
    static int hasLoggedFilled = 0;
    if (!hasLoggedFilled) {
        // fprintf(stderr, "[PCMInputStream.Filled] Filled check on device %u\n", stream->deviceID);
        hasLoggedFilled = 1;
    }
    // Future: return number of available frames in buffer
    return 0;
}

int PCMInputStream_Read(PCMInputStream* stream, float* outBuffer, int frameCount) {
    if (!stream || !outBuffer) return 0;
    // fprintf(stderr, "[PCMInputStream_Read] Read requested for device %u, frameCount: %d\n", stream->deviceID, frameCount);
    // Future: read up to frameCount samples into outBuffer
    return 0;
}

void PCMInputStream_Write(PCMInputStream* stream, const float* samples, int frameCount) {
    if (!stream || !samples) return;
    // fprintf(stderr, "[PCMInputStream_Write] Write requested for device %u, frameCount: %d\n", stream->deviceID, frameCount);
    // Future: write samples into internal buffer
}

int PCMInputStream_ReadChannel(PCMInputStream* stream, float* outBuffer, int frameCount, int channelIndex) {
    if (!stream || !outBuffer || channelIndex < 0 || channelIndex >= MAX_CHANNELS) return 0;

    // Pull audio data from the ring buffer into the output buffer.
    return readSingleChannelFromRingBuffer(stream->ringBuffer, channelIndex, outBuffer, frameCount);
}
