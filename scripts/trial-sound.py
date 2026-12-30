#!/usr/bin/env python3
"""Speaks a made-up talk with two of the Mac's voices, for `device.sh --trial`.

    trial-sound.py <folder for work> <Swift file to write>
"""
import array, base64, subprocess, sys, wave

work, target = sys.argv[1:]
LINES = [
    ("Samantha", "Good morning. Shall we go through the plan for the garden party on Saturday?"),
    ("Daniel", "Yes, please. I have ordered twelve chairs and two long tables from the village hall."),
    ("Samantha", "Great. Somebody has to collect them on Friday afternoon, before five o'clock."),
    ("Daniel", "I can do that. My brother has a van, and he is free after three."),
    ("Samantha", "Then I will bake the apple cake and bring the lemonade."),
    ("Daniel", "And if it rains, we move everything into the old barn."),
]
samples = array.array("h")
for number, (voice, text) in enumerate(LINES):
    piece = f"{work}/{number}.wav"
    for attempt in range(3):
        # It hung once for no visible reason and worked right after.
        try:
            subprocess.run(["say", "-v", voice, "--file-format=WAVE", "--data-format=LEI16@16000", "-o", piece, text], check=True, timeout=20)
            break
        except subprocess.TimeoutExpired:
            if attempt == 2:
                sys.exit("trial-sound: the Mac's voices do not answer; try again")
    with wave.open(piece) as file:
        samples.frombytes(file.readframes(file.getnframes()))
    samples.extend([0] * 6400)
if len(samples) < 16000 * 15 or max(samples) < 1000:
    sys.exit("trial-sound: the Mac's voices said nothing")
with wave.open(f"{work}/talk.wav", "wb") as file:
    file.setnchannels(1), file.setsampwidth(2), file.setframerate(16000)
    file.writeframes(samples.tobytes())
subprocess.run(["afconvert", "-f", "m4af", "-d", "aac", "-b", "32000", f"{work}/talk.wav", f"{work}/talk.m4a"], check=True)
with open(f"{work}/talk.m4a", "rb") as file:
    sound = base64.b64encode(file.read()).decode()
with open(target, "w") as file:
    file.write(f"""#if BACKGROUND_TRIAL
enum TrialSoundData {{
    static let text = \"\"\"
    {" ".join(text for _, text in LINES)}
    \"\"\"
    static let sound = "{sound}"
}}
#endif
""")
print(f"trial-sound: {len(samples) / 16000:.0f} s, {len(sound) // 1024} KB")
