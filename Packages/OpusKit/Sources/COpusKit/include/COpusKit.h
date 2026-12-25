#ifndef COPUSKIT_H
#define COPUSKIT_H

#include <opus.h>
#include <opusenc.h>
#include <opusfile.h>

/// `ope_encoder_ctl` for the requests that set one integer. The library's own
/// function takes a variable argument list, which Swift cannot call.
int copuskit_encoder_set(OggOpusEnc *encoder, int request, opus_int32 value);

#endif
