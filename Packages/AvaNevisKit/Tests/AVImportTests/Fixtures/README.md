Made for these tests with FFmpeg from its own test signals (`lavfi`): sine tones and black pictures.
Nothing in them comes from anybody else. The tests do not need FFmpeg.

All with `-fflags +bitexact -flags:v +bitexact -flags:a +bitexact -map_metadata -1`.

| File | Input | Options |
|---|---|---|
| `xing.mp3` | `sine=440:r=8000:d=3` | `-c:a libmp3lame -b:a 8k` |
| `plain.mp3` | the same | `-c:a libmp3lame -b:a 8k -write_xing 0 -id3v2_version 0` |
| `vorbis.ogg` | `sine=440:r=8000:d=1` | `-c:a libvorbis` |
| `speech.amr` | `sine=440:r=8000:d=3` | `-c:a libopencore_amrnb -b:a 4.75k` |
| `video.mp4` | `color=black:s=16x16:r=2:d=1`, `sine=440:r=22050:d=1` | `-c:v mpeg4 -c:a aac -b:a 16k` |
| `silent.mp4` | `color=black:s=16x16:r=2:d=1` | `-c:v mpeg4` |
| `two-tracks.mov` | as `video.mp4`, and `sine=2000:r=22050:d=1` | `-map 0 -map 1 -map 2 -c:v mpeg4 -c:a aac -b:a 16k` |
| `stream.ts` | `sine=440:r=22050:d=1` | `-c:a aac -b:a 16k -f mpegts` |
| `sound.mkv` | the same | `-c:a aac -b:a 16k` |
| `sound.webm` | `sine=440:r=48000:d=1` | `-c:a libopus -b:a 8k` |
| `sound.avi` | `sine=440:r=8000:d=1` | `-c:a libmp3lame -b:a 8k` |
