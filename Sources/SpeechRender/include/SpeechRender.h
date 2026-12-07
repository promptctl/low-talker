#ifndef SPEECH_RENDER_H
#define SPEECH_RENDER_H
#include <AudioToolbox/AudioToolbox.h>
#include <stdbool.h>
#include <stdint.h>

typedef struct SpeechRender SpeechRender;
SpeechRender *SpeechRenderCreate(uint32_t maximumPull, uint32_t blockSize, uint32_t blocks);
void SpeechRenderDestroy(SpeechRender *);
uint64_t SpeechRenderBegin(SpeechRender *);
void SpeechRenderAbort(SpeechRender *, uint64_t generation);
void SpeechRenderStop(SpeechRender *);
bool SpeechRenderAwaitDrained(SpeechRender *, uint64_t generation);
void SpeechRenderFinish(SpeechRender *, uint64_t generation);
bool SpeechRenderWrite(SpeechRender *, uint64_t generation, const float *, uint32_t count);
OSStatus SpeechRenderPull(SpeechRender *, bool offline, AudioUnitRenderActionFlags *, uint32_t count, AudioBufferList *);
#endif
