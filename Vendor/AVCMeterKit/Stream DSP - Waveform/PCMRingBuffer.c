#include "PCMRingBuffer.h"
#include <stdlib.h>
#include <string.h>
#include <pthread.h>
#include <stdio.h>
#include <time.h>  // Added as per instructions



// Allocate and initialize a new PCM ring buffer with the given capacity and channel count.
PCMRingBuffer* createPCMRingBuffer(int capacity, int channelCount) {
    if (capacity <= 0 || channelCount <= 0) {
        fprintf(stderr, "[PCMRingBuffer] Invalid capacity (%d) or channelCount (%d)\n", capacity, channelCount);
        return NULL;
    }

    PCMRingBuffer* rb = (PCMRingBuffer*)malloc(sizeof(PCMRingBuffer));
    if (!rb) {

        return NULL;
    }
    rb->capacity = capacity;
    rb->channelCount = channelCount;
    pthread_mutex_init(&rb->lock, NULL);

    rb->buffers = (float**)calloc(channelCount, sizeof(float*));
    for (int ch = 0; ch < channelCount; ++ch) {
        rb->buffers[ch] = (float*)calloc(capacity, sizeof(float));
    }

    rb->writeIndices = (int*)calloc(channelCount, sizeof(int));
    rb->readIndices = (int*)calloc(channelCount, sizeof(int));
    rb->fillCounts = (int*)calloc(channelCount, sizeof(int));

    return rb;
}

// Retrieve the current fill level of a specific channel in the ring buffer
int getSingleChannelFillLevel(PCMRingBuffer* rb, int channelIndex) {
    if (!rb || channelIndex < 0 || channelIndex >= rb->channelCount || !rb->fillCounts) return 0;
    pthread_mutex_lock(&rb->lock);
    int fill = rb->fillCounts[channelIndex];
    pthread_mutex_unlock(&rb->lock);
    return fill;
}

// Free all memory associated with the PCM ring buffer, including buffers and index arrays.
void destroyPCMRingBuffer(PCMRingBuffer* rb) {
    if (!rb) return;
    for (int ch = 0; ch < rb->channelCount; ++ch) {
        free(rb->buffers[ch]);
    }
    free(rb->buffers);
    free(rb->writeIndices);
    free(rb->readIndices);
    free(rb->fillCounts);
    pthread_mutex_destroy(&rb->lock);
    free(rb);
}

// Reports aggregate buffer fill across all channels.
int getPCMRingBufferFillLevel(PCMRingBuffer* rb) {
    if (!rb || !rb->fillCounts) return 0;
    int total = 0;
    for (int i = 0; i < rb->channelCount; ++i) {
        total += rb->fillCounts[i];
    }
    return total;
}

// Keep the newest samples when the reader stalls. Equal indices can mean
// either a full or an empty channel, so the fill count is authoritative.
static inline void pushSample(PCMRingBuffer *rb, int channel, float value) {
    int index = rb->writeIndices[channel];
    rb->buffers[channel][index] = value;
    int next = index + 1 == rb->capacity ? 0 : index + 1;
    rb->writeIndices[channel] = next;
    if (rb->fillCounts[channel] == rb->capacity) {
        rb->readIndices[channel] = next;
    } else {
        rb->fillCounts[channel]++;
    }
}

// Write interleaved multi-channel PCM data into the ring buffer (frame-wise).
void writePCMToRingBuffer(PCMRingBuffer* rb, float** pcmData, int frames) {
    if (!rb) return;

    pthread_mutex_lock(&rb->lock);
    for (int i = 0; i < frames; ++i) {
        for (int ch = 0; ch < rb->channelCount; ++ch) {
            pushSample(rb, ch, pcmData[ch][i]);
        }
    }
    pthread_mutex_unlock(&rb->lock);
}

// Read interleaved multi-channel PCM data from the ring buffer into provided output arrays.
int readPCMFromRingBuffer(PCMRingBuffer* rb, float** outData, int frames) {
    if (!rb || !outData || frames <= 0) return 0;

    pthread_mutex_lock(&rb->lock);
    for (int ch = 0; ch < rb->channelCount; ++ch) {
        if (rb->fillCounts[ch] < frames) frames = rb->fillCounts[ch];
    }
    for (int i = 0; i < frames; ++i) {
        for (int ch = 0; ch < rb->channelCount; ++ch) {
            outData[ch][i] = rb->buffers[ch][rb->readIndices[ch]];
            rb->readIndices[ch] = (rb->readIndices[ch] + 1) % rb->capacity;
            if (rb->fillCounts[ch] > 0) {
                rb->fillCounts[ch]--;
            }
        }
    }
    pthread_mutex_unlock(&rb->lock);
    return frames;
}

// Read a single channel of audio from the ring buffer, returning the number of frames actually read.
int readSingleChannelFromRingBuffer(PCMRingBuffer* rb, int channelIndex, float* outData, int frames) {
    if (!rb || !outData || channelIndex < 0 || channelIndex >= rb->channelCount) return 0;

    pthread_mutex_lock(&rb->lock);

    int available = rb->fillCounts[channelIndex];
    int count = (frames < available) ? frames : available;
    for (int i = 0; i < count; ++i) {
        outData[i] = rb->buffers[channelIndex][rb->readIndices[channelIndex]];
        rb->readIndices[channelIndex] = (rb->readIndices[channelIndex] + 1) % rb->capacity;
        if (rb->fillCounts[channelIndex] > 0) {
            rb->fillCounts[channelIndex]--;
        }
    }
    pthread_mutex_unlock(&rb->lock);


    return count;
}

// Reset all read and write indices for the ring buffer, effectively clearing it.
void clearPCMRingBuffer(PCMRingBuffer* rb) {
    if (!rb) return;
    pthread_mutex_lock(&rb->lock);
    for (int ch = 0; ch < rb->channelCount; ++ch) {
        rb->readIndices[ch] = 0;
        rb->writeIndices[ch] = 0;
        rb->fillCounts[ch] = 0;
    }
    pthread_mutex_unlock(&rb->lock);
}

// Write a single channel's PCM data into the ring buffer with a specified stride.
void writeSingleChannelToRingBuffer(PCMRingBuffer* rb, int channelIndex, const float* samples, int frameCount, int stride) {
    if (!rb || !samples || channelIndex < 0 || channelIndex >= rb->channelCount) return;
    if (!rb->buffers || !rb->buffers[channelIndex]) return;
    if (!rb->writeIndices) return;

    pthread_mutex_lock(&rb->lock);

    for (int i = 0; i < frameCount; ++i) {
        pushSample(rb, channelIndex, samples[i * stride]);
    }

    pthread_mutex_unlock(&rb->lock);
}

// Write min and max float values into the first two channels of the buffer for visual metering or diagnostics.
void writeMinMaxToRingBuffer(PCMRingBuffer* buffer, float minValue, float maxValue) {
    if (!buffer || buffer->channelCount < 2) return;

    pthread_mutex_lock(&buffer->lock);

    pushSample(buffer, 0, minValue);
    pushSample(buffer, 1, maxValue);

    pthread_mutex_unlock(&buffer->lock);
}
