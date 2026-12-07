#include "SpeechRender.h"
#include <mach/mach.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

typedef struct { uint64_t generation; uint32_t count; } Slot;

// One writer and one AU render thread. A release store transfers ownership of
// each slot. Only its current owner touches its ordinary PCM bytes.
struct SpeechRender {
    _Atomic uint64_t generation, finished, drained, read, write;
    _Atomic bool wantData, wantSpace, wantDrain;
    semaphore_t data, space, drain;
    uint32_t maximumPull, blockSize, blocks, offset;
    uint32_t savedCount;
    uint64_t savedGeneration;
    Slot *slots;
    float *pcm, *scratch, *saved;
};

static void wake(_Atomic bool *waiting, semaphore_t semaphore) {
    if (atomic_exchange(waiting, false)) semaphore_signal(semaphore);
}

SpeechRender *SpeechRenderCreate(uint32_t maximumPull, uint32_t blockSize, uint32_t blocks) {
    if (!maximumPull || !blockSize || blocks < 2) return NULL;
    SpeechRender *r = calloc(1, sizeof(*r));
    if (!r) return NULL;
    r->maximumPull = maximumPull; r->blockSize = blockSize; r->blocks = blocks;
    r->slots = calloc(blocks, sizeof(Slot));
    r->pcm = calloc((size_t)blockSize * blocks, sizeof(float));
    r->scratch = calloc(maximumPull, sizeof(float));
    r->saved = calloc(maximumPull, sizeof(float));
    if (!r->slots || !r->pcm || !r->scratch || !r->saved ||
        semaphore_create(mach_task_self(), &r->data, SYNC_POLICY_FIFO, 0) != KERN_SUCCESS ||
        semaphore_create(mach_task_self(), &r->space, SYNC_POLICY_FIFO, 0) != KERN_SUCCESS ||
        semaphore_create(mach_task_self(), &r->drain, SYNC_POLICY_FIFO, 0) != KERN_SUCCESS) {
        SpeechRenderDestroy(r); return NULL;
    }
    return r;
}

void SpeechRenderDestroy(SpeechRender *r) {
    if (r->data) semaphore_destroy(mach_task_self(), r->data);
    if (r->space) semaphore_destroy(mach_task_self(), r->space);
    if (r->drain) semaphore_destroy(mach_task_self(), r->drain);
    free(r->slots); free(r->pcm); free(r->scratch); free(r->saved); free(r);
}

uint64_t SpeechRenderBegin(SpeechRender *r) {
    uint64_t gen = atomic_fetch_add(&r->generation, 1) + 1;
    wake(&r->wantData, r->data); wake(&r->wantSpace, r->space);
    wake(&r->wantDrain, r->drain);
    return gen;
}

void SpeechRenderFinish(SpeechRender *r, uint64_t gen) {
    // Completion of an older producer cannot mark a newer request finished.
    uint64_t last = atomic_load(&r->finished);
    while (last < gen && !atomic_compare_exchange_weak(&r->finished, &last, gen)) {}
    wake(&r->wantData, r->data);
}

void SpeechRenderAbort(SpeechRender *r, uint64_t gen) {
    uint64_t expected = gen;
    if (atomic_compare_exchange_strong(&r->generation, &expected, gen + 1)) {
        SpeechRenderFinish(r, gen + 1);
        wake(&r->wantSpace, r->space); wake(&r->wantDrain, r->drain);
    }
}

bool SpeechRenderAwaitDrained(SpeechRender *r, uint64_t gen) {
    while (atomic_load(&r->generation) == gen && atomic_load(&r->drained) < gen) {
        atomic_store(&r->wantDrain, true);
        if (atomic_load(&r->generation) == gen && atomic_load(&r->drained) < gen) semaphore_wait(r->drain);
        atomic_store(&r->wantDrain, false);
    }
    return atomic_load(&r->drained) == gen;
}

void SpeechRenderStop(SpeechRender *r) {
    SpeechRenderFinish(r, SpeechRenderBegin(r));
}

bool SpeechRenderWrite(SpeechRender *r, uint64_t gen, const float *pcm, uint32_t count) {
    if (!count || count > r->blockSize) return false;
    uint64_t write = atomic_load(&r->write);
    while (atomic_load(&r->generation) == gen) {
        if (write - atomic_load(&r->read) < r->blocks) {
            size_t slot = write % r->blocks;
            memcpy(r->pcm + slot * r->blockSize, pcm, count * sizeof(float));
            r->slots[slot] = (Slot){gen, count};
            atomic_store(&r->write, write + 1);
            wake(&r->wantData, r->data);
            return true;
        }
        atomic_store(&r->wantSpace, true);
        if (write - atomic_load(&r->read) >= r->blocks && atomic_load(&r->generation) == gen)
            semaphore_wait(r->space);
        atomic_store(&r->wantSpace, false);
    }
    return false;
}

static void consume(SpeechRender *r, uint64_t read) {
    r->offset = 0;
    atomic_store(&r->read, read + 1);
    wake(&r->wantSpace, r->space);
}

OSStatus SpeechRenderPull(SpeechRender *r, bool offline, AudioUnitRenderActionFlags *flags,
                          uint32_t count, AudioBufferList *output) {
    if (count > r->maximumPull) return kAudioUnitErr_TooManyFramesToProcess;
    if (output->mNumberBuffers != 1) return kAudio_ParamError;
    AudioBuffer *buffer = &output->mBuffers[0];
    if (buffer->mData && buffer->mDataByteSize < count * sizeof(float)) return kAudio_ParamError;
    float *dst = buffer->mData ? buffer->mData : r->scratch;
    buffer->mData = dst;
    uint64_t gen = atomic_load(&r->generation);
    if (r->savedGeneration != gen) {
        r->savedCount = 0;
        r->savedGeneration = gen;
    }
    uint32_t restored = r->savedCount < count ? r->savedCount : count;
    memcpy(dst, r->saved, restored * sizeof(float));
    uint32_t copied = restored;
    *flags &= ~kAudioOfflineUnitRenderAction_Complete;
    while (copied < count) {
        if (gen != atomic_load(&r->generation)) { copied = 0; break; }
        uint64_t read = atomic_load(&r->read);
        if (read < atomic_load(&r->write)) {
            size_t slot = read % r->blocks;
            Slot meta = r->slots[slot];
            if (meta.generation > gen) { copied = 0; break; }
            if (meta.generation < gen) { consume(r, read); continue; }
            uint32_t available = meta.count - r->offset;
            uint32_t n = count - copied < available ? count - copied : available;
            memcpy(dst + copied, r->pcm + slot * r->blockSize + r->offset, n * sizeof(float));
            copied += n; r->offset += n;
            if (r->offset == meta.count) consume(r, read);
            continue;
        }
        if (atomic_load(&r->finished) >= gen) {
            // The producer may have published its last write between our
            // empty observation and its terminal store. Drain that slot first.
            if (read == atomic_load(&r->write)) break;
            continue;
        }
        // AUAudioUnit's renderingOffline contract permits a secondary producer
        // to wake an offline pull. Never park a realtime caller.
        if (!offline) {
            // Preserve this incomplete pull while releasing slots for the
            // producer. A host can ask for more than the entire queued audio.
            memcpy(r->saved, dst, copied * sizeof(float));
            r->savedCount = copied;
            buffer->mDataByteSize = 0;
            return kAudioUnitErr_CannotDoInCurrentContext;
        }
        atomic_store(&r->wantData, true);
        if (read == atomic_load(&r->write) && atomic_load(&r->finished) < gen && atomic_load(&r->generation) == gen)
            semaphore_wait(r->data);
        atomic_store(&r->wantData, false);
    }
    if (gen != atomic_load(&r->generation)) copied = 0;
    r->savedCount -= restored;
    if (r->savedCount) memmove(r->saved, r->saved + restored, r->savedCount * sizeof(float));
    if (copied < count || (!r->savedCount && atomic_load(&r->finished) >= gen && atomic_load(&r->read) == atomic_load(&r->write))) {
        *flags |= kAudioOfflineUnitRenderAction_Complete;
        memset(dst + copied, 0, (count - copied) * sizeof(float));
        if (gen == atomic_load(&r->generation)) {
            atomic_store(&r->drained, gen);
            wake(&r->wantDrain, r->drain);
        }
    }
    buffer->mDataByteSize = copied * sizeof(float);
    return noErr;
}
