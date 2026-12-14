"""Render the native DEBUG Desk with generated, explicitly labelled dialogue.

After scripts/check.sh, from the source root run
    python3 -B Tools/replay_demo.py --app .build/debug/Telemio --output dist/example.mp4
    python3 -B Tools/replay_demo.py --verify --output dist/example.mp4

The first command needs the local ffmpeg (drawtext, showwaves, libx264), ffprobe
and espeak-ng tools. Optionally pass --source MOVIE --captions SRT to prepend
the first 12 seconds of an authorized local recording, including its audio.
This is a native per-frame render of the Desk and real Session review actions.
It does not record the desktop or measure live playback performance.
"""
import argparse
from array import array
import hashlib
import json
import math
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import wave

FPS = 10
SIZE = (1536, 1030)
SECONDS = {"dialogue": 18, "source": 12}
REACTIONS = {"frustrated", "bored", "interested"}
SAMPLE_RATE = 16000
FIXTURE_LABEL = "Generated QA dialogue with synthetic voices and scripted captions"


def require(value, message):
    if not value:
        raise ValueError(message)


def run(args, timeout=180):
    result = subprocess.run(args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, timeout=timeout)
    if result.returncode:
        raise ValueError(f"{Path(args[0]).name} failed ({result.returncode}). Check local tools, inputs and DEBUG build.")
    return result.stdout


def digest(path):
    sha = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            sha.update(chunk)
    return sha.hexdigest()


def fixture(out):
    """Generate only the input movie and SRT. Telemio renders all UI."""
    out = Path(out).absolute()
    out.mkdir(parents=True, exist_ok=True)
    movie, text = out / "Sample conversation.mp4", out / "Sample conversation.srt"
    turns = [("Ada", "Where are you getting stuck?"),
             ("Bob", "I'm frustrated with setup."),
             ("Bob", "I'm bored with this demo."),
             ("Ada", "How about a guided setup?"),
             ("Bob", "I'm interested in setup."),
             ("Ada", "Can we meet Friday at ten?"),
             ("Bob", "Yes, that works for us.")]
    labels, draw = [], []

    def ts(t):
        return f"00:00:{t // 1000:02d},{t % 1000:03d}"

    def label(line, y, size, color, options=""):
        return (f"drawtext=fontfile=/System/Library/Fonts/Helvetica.ttc:text='{line}':"
                f"fontcolor=0x{color}:fontsize={size}:x=(w-text_w)/2:y={y}" + options)

    audio = out / "conversation.wav"
    with wave.open(str(audio), "wb") as wav:
        wav.setparams((1, 2, 22050, 0, "NONE", "NONE"))
        wav.writeframes(bytes(22050))
        for index, (name, line) in enumerate(turns, 1):
            speech = out / f"spoken{index}.wav"
            voice = "en-us+f3" if name == "Ada" else "en-us+m3"
            run(["espeak-ng", "-v", voice, "-s", "155", "-w", speech, line])
            with wave.open(str(speech), "rb") as src:
                require(src.getparams()[:3] == (1, 2, 22050), "Unsupported voice fixture format")
                start = round(wav.tell() * 1000 / 22050)
                wav.writeframes(src.readframes(src.getnframes()))
                end = round(wav.tell() * 1000 / 22050)
            labels.append(f"{index}\n{ts(start)} --> {ts(end)}\n{name}: {line}\n\n")
            info = "   /   My team" if name == "Ada" else "   /   Buyer"
            color = "8DD5FF" if name == "Ada" else "55E8CD"
            condition = f":enable='between(t,{start/1000},{end/1000+0.3})'"
            draw.append(label(name + info, 198, 32, color, condition))
            draw.append(label(line.replace("I'm", "I’m"), 263, 55, "ECF5F8", condition))
            wav.writeframes(bytes(17640))
        seconds = SECONDS["dialogue"]
        require(wav.tell() <= seconds * 22050, "Voice fixture runs past the 18-second timeline")
        wav.writeframes(bytes(2 * (seconds * 22050 - wav.tell())))
    text.write_text("".join(labels), encoding="utf-8")
    title = label("SPEAKER REVIEW     /     GENERATED QA DIALOGUE", 86, 23, "9EBAC9")
    credit = label("Synthetic voices    ·    Scripted captions", 686, 24, "9EBAC9")
    graph = ("[0:a]aresample=48000,showwaves=s=1200x180:mode=cline:n=2:colors=0x4AD9C1:"
             "scale=sqrt:draw=full,format=rgba[wave];"
             f"color=c=0x0B141D:s=1440x810:r=20:d={seconds}[bg];[bg][wave]overlay=120:397,"
             + ",".join([title, *draw, credit]) + "[v]")
    run(["ffmpeg", "-v", "error", "-nostdin", "-n", "-i", audio, "-filter_complex", graph,
         "-map", "[v]", "-map", "0:a", "-t", str(seconds), "-c:v", "libx264",
         "-crf", "17", "-preset", "fast", "-pix_fmt", "yuv420p", "-c:a", "aac", movie])
    return movie, text


def native_app(path):
    path = path.resolve(strict=True)
    require(path.name == "Telemio" and path.is_file() and os.access(path, os.X_OK),
            "A built Telemio DEBUG executable is required")
    with path.open("rb") as handle:
        magic = handle.read(4)
    require(magic in (bytes.fromhex("cffaedfe"), bytes.fromhex("cafebabe"), bytes.fromhex("cafebabf")),
            "Expected a native macOS executable, not a scripted substitute")
    return path


def validate_take(record, kind):
    count = SECONDS[kind] * FPS
    require(set(record) == {"kind", "renderer", "fps", "sourcePTS", "audioWindows",
                            "selectedFrames", "accepted", "boxesOnly"}, "Unexpected native take fields")
    require(record["kind"] == kind and record["renderer"] == "Telemio.Desk" and record["fps"] == FPS,
            "Missing native Desk evidence")
    pts = record["sourcePTS"]
    require(isinstance(pts, list) and len(pts) == count, "Missing rendered frames")
    require(all(type(t) in (int, float) and math.isfinite(t) and t >= 0 and
                -0.00001 <= i / FPS - t <= 0.10001 and (i == 0 or t > pts[i-1])
                for i, t in enumerate(pts)), "Source clock is stale, ahead or discontinuous")
    require(type(record["audioWindows"]) is int and record["audioWindows"] > 0, "No analyzed audio")
    selected = record["selectedFrames"]
    require(type(selected) is int and 0 <= selected <= count and type(record["boxesOnly"]) is bool,
            "Invalid participant evidence")
    if kind == "source":
        require(selected > 0 and record["accepted"] == [], "Missing native participant selection")
    else:
        require(selected == 0 and sorted(record["accepted"]) == sorted(REACTIONS),
                "Missing reviewed dialogue reactions")


def probe(movie):
    return json.loads(run(["ffprobe", "-v", "error", "-show_entries",
                           "stream=codec_type,codec_name,width,height,duration,nb_frames,avg_frame_rate,sample_rate",
                           "-of", "json", movie]))["streams"]


def validate_streams(streams, seconds):
    videos = [s for s in streams if s["codec_type"] == "video"]
    sounds = [s for s in streams if s["codec_type"] == "audio"]
    require(len(videos) == len(sounds) == 1 and len(streams) == 2, "Expected one video and one audio stream")
    video, sound = videos[0], sounds[0]
    require((video["width"], video["height"]) == SIZE and video["codec_name"] == "h264" and
            int(video["nb_frames"]) == seconds * FPS and video["avg_frame_rate"] == f"{FPS}/1",
            "Unexpected frame count, dimensions or codec")
    require(sound["codec_name"] == "aac" and int(sound["sample_rate"]) == 48000, "Expected AAC at 48 kHz")
    require(all(abs(float(s["duration"]) - seconds) < 0.1 for s in streams), "Truncated audio or video")


def envelope(samples, seconds):
    """One normalized RMS value per 100 ms. Never store samples in the proof."""
    width = SAMPLE_RATE // 10
    require(len(samples) >= seconds * SAMPLE_RATE - width, "Audio ends early")
    values = []
    for i in range(0, seconds * SAMPLE_RATE, width):
        chunk = samples[i:i+width]
        values.append(math.sqrt(sum(v * v for v in chunk) / width) / 32768)
    require(max(values) >= 0.003 and sum(v > 0.001 for v in values) >= 5, "Required speech is silent")
    return values


def audio(movie, start, seconds):
    raw = run(["ffmpeg", "-v", "error", "-nostdin", "-ss", str(start), "-i", movie,
               "-t", str(seconds), "-map", "0:a:0", "-ac", "1", "-ar", str(SAMPLE_RATE),
               "-f", "s16le", "-"])
    return envelope(array("h", raw), seconds)


def similarity(a, b):
    require(len(a) == len(b), "Audio timeline mismatch")
    denominator = math.sqrt(sum(x*x for x in a) * sum(x*x for x in b))
    value = sum(x*y for x, y in zip(a, b)) / denominator if denominator > 0 else 0
    require(value >= 0.95, "Rendered audio does not match the input timeline")
    return round(value, 5)


def desk_changes(raw, seconds):
    # Inspect the right inspector and lower timeline separately from the movie.
    width, height = 192, 128
    stride = width * height
    require(len(raw) == stride * seconds * 2, "Incomplete decoded video")
    region = [y * width + x for y in range(8, height - 2) for x in range(4, width - 4)
              if x >= 156 or y >= 106]
    first = [raw[i] for i in region]
    require(max(first) - min(first) > 20, "Blank native Desk")
    changed = max(sum(abs(raw[j+i] - raw[i]) > 10 for i in region)
                  for j in range(stride, len(raw), stride))
    require(changed > 30, "No visible inspector or timeline movement")
    return changed


def decoded_changes(movie, start, seconds):
    raw = run(["ffmpeg", "-v", "error", "-nostdin", "-ss", str(start), "-i", movie,
               "-t", str(seconds), "-map", "0:v:0", "-vf", "fps=2,scale=192:128:flags=area,format=gray",
               "-f", "rawvideo", "-"])
    return desk_changes(raw, seconds)


def render(app, folder, kind, movie, captions):
    require(movie.is_file() and captions.is_file() and captions.stat().st_size > 0,
            "Movie and matching local captions are required")
    require(any(s["codec_type"] == "video" for s in probe(movie)), "No source video")
    reference = audio(movie, 0, SECONDS[kind])
    run([app, "--review-take", movie, captions, folder, kind, str(SECONDS[kind])], timeout=900)
    record = json.loads((folder / "take.json").read_bytes())
    validate_take(record, kind)
    required = {f"{index:05d}.jpg" for index in range(SECONDS[kind] * FPS)}
    require({p.name for p in folder.glob("*.jpg")} == required and
            all((folder / name).is_file() and not (folder / name).is_symlink() and
                (folder / name).stat().st_size for name in required), "Incomplete native JPEG sequence")
    return record, reference


def mux(takes, destination):
    args = ["ffmpeg", "-v", "error", "-nostdin", "-n"]
    graph, inputs = [], []
    for index, (kind, frames, movie) in enumerate(takes):
        duration = SECONDS[kind]
        args.extend(["-framerate", str(FPS), "-i", frames / "%05d.jpg",
                     "-t", str(duration), "-i", movie])
        graph.append(f"[{index*2}:v:0]setsar=1,format=yuv420p,setpts=PTS-STARTPTS[v{index}]")
        graph.append(f"[{index*2+1}:a:0]aresample=48000:async=1:first_pts=0,"
                     f"aformat=channel_layouts=stereo,atrim=end={duration},asetpts=PTS-STARTPTS[a{index}]")
        inputs.append(f"[v{index}][a{index}]")
    graph.append("".join(inputs) + f"concat=n={len(inputs)}:v=1:a=1[video][audio]")
    args.extend(["-filter_complex", ";".join(graph), "-map", "[video]", "-map", "[audio]",
                 "-map_metadata", "-1", "-map_chapters", "-1", "-r", str(FPS),
                 "-c:v", "libx264", "-preset", "fast", "-crf", "17", "-pix_fmt", "yuv420p",
                 "-c:a", "aac", "-b:a", "160k", "-movflags", "+faststart", destination])
    run(args, timeout=600)


def verify(movie, proof, references=None):
    require(proof["schemaVersion"] == 1 and proof["fixture"] == FIXTURE_LABEL and
            proof["movieSHA256"] == digest(movie), "Movie or proof changed")
    takes = proof["takes"]
    kinds = [t["kind"] for t in takes]
    require(kinds in (["dialogue"], ["source", "dialogue"]), "Unexpected demo order")
    validate_streams(probe(movie), sum(SECONDS[k] for k in kinds))
    start, measured = 0, []
    for index, (kind, take) in enumerate(zip(kinds, takes)):
        validate_take(take, kind)
        seconds = SECONDS[kind]
        levels = audio(movie, start, seconds)
        stats = dict(kind=kind, seconds=seconds, changedPixels=decoded_changes(movie, start, seconds),
                     peakRMS=round(max(levels), 6), audibleWindows=sum(v > 0.001 for v in levels))
        if references is not None:
            stats["sourceAudioSimilarity"] = similarity(levels, references[index])
        else:
            previous = proof["decoded"][index]
            require(previous["kind"] == kind and previous["sourceAudioSimilarity"] >= 0.95,
                    "Missing source audio proof")
        measured.append(stats)
        start += seconds
    return measured


def create(app, output, proof_path, source=None, captions=None):
    require((source is None) == (captions is None), "Supply both --source and --captions")
    require(not any(p.exists() or p.is_symlink() for p in (output, proof_path)), "Choose a new output path")
    binary = native_app(app)
    output.parent.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(prefix=".telemio-demo-", dir=output.parent) as folder:
        root = Path(folder)
        segments = []
        if source is not None:
            segments.append(("source", source.resolve(strict=True), captions.resolve(strict=True)))
        segments.append(("dialogue", *fixture(root / "fixture")))
        records, references, inputs = [], [], []
        for kind, movie, labels in segments:
            frames = root / kind
            record, reference = render(binary, frames, kind, movie, labels)
            records.append(record)
            references.append(reference)
            inputs.append((kind, frames, movie))
        movie = root / "walkthrough.mp4"
        mux(inputs, movie)
        proof = dict(schemaVersion=1, fixture=FIXTURE_LABEL, binarySHA256=digest(binary),
                     movieSHA256=digest(movie), takes=records)
        proof["decoded"] = verify(movie, proof, references)
        report = root / "proof.json"
        report.write_text(json.dumps(proof, indent=2, sort_keys=True, allow_nan=False) + "\n")
        # Publish only after a separate decode, and never overwrite a prior take.
        os.link(movie, output)
        try:
            os.link(report, proof_path)
        except BaseException:
            output.unlink()
            raise
        return proof["decoded"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=Path(".build/debug/Telemio"))
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--source", type=Path)
    parser.add_argument("--captions", type=Path)
    parser.add_argument("--verify", action="store_true", help="Decode an existing take and compare its proof")
    args = parser.parse_args()
    os.umask(0o077)
    output = args.output.absolute()
    require(output.suffix.lower() == ".mp4", "Use an .mp4 output path")
    proof_path = output.with_suffix(".proof.json")
    if args.verify:
        require(args.source is None and args.captions is None, "Verification uses the movie and proof only")
        result = verify(output, json.loads(proof_path.read_bytes()))
    else:
        result = create(args.app, output, proof_path, args.source, args.captions)
    print(json.dumps({"renderer": "Telemio.Desk", "fixture": FIXTURE_LABEL, "decoded": result}, sort_keys=True))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, TypeError, IndexError, OSError, subprocess.TimeoutExpired) as error:
        sys.exit(f"Walkthrough validation failed: {error}")
