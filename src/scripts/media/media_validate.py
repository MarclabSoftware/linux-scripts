"""Reject incomplete video conversions before publication or source archival."""

from __future__ import annotations

import argparse
import collections
import fractions
import json
import math
import subprocess
import sys
from typing import TYPE_CHECKING, cast

if TYPE_CHECKING:
    from collections.abc import Collection
    from typing import TypedDict

    class Metadata(TypedDict, total=False):
        """Stream or container fields used from ffprobe's JSON output."""

        duration: str
        tags: dict[str, str]
        start_time: str
        format_name: str
        avg_frame_rate: str
        r_frame_rate: str
        nb_read_frames: str
        field_order: str
        codec_type: str
        channels: int

    class ProbeResult(TypedDict):
        """The two ffprobe sections requested by probe()."""

        streams: list[Metadata]
        format: Metadata


TIMELINE_TOLERANCE = 0.12
BOB_RATE_TOLERANCE = 0.01


def probe(path: str) -> ProbeResult:
    """Count decoded frames and reject diagnostics from ffprobe.

    Returns:
        Container and per-stream metadata.

    Raises:
        ValueError: Decoding failed or ffprobe returned malformed metadata.

    """
    result = subprocess.run(
        [
            "ffprobe",
            "-v",
            "error",
            "-count_frames",
            "-show_streams",
            "-show_format",
            "-of",
            "json",
            path,
        ],
        capture_output=True,
        text=True,
        check=True,
    )
    if result.stderr.strip():
        raise ValueError(f"decode errors while counting frames: {path}: {result.stderr.strip()}")
    document: object = json.loads(result.stdout)
    if (
        not isinstance(document, dict)
        or not isinstance(document.get("format"), dict)
        or not isinstance(document.get("streams"), list)
        or not all(
            isinstance(stream, dict) and isinstance(stream.get("codec_type"), str)
            for stream in document["streams"]
        )
    ):
        raise ValueError(f"invalid ffprobe metadata: {path}")
    return cast("ProbeResult", document)


def duration(stream: Metadata) -> float | None:
    """Read seconds from the numeric field or a Matroska duration tag.

    Returns:
        Duration in seconds, or None when unavailable.

    """
    value = stream.get("duration")
    if value is not None and value != "N/A":
        seconds = float(value)
        return seconds if math.isfinite(seconds) else None
    value = stream.get("tags", {}).get("DURATION")
    if value is not None and value:
        hours, minutes, seconds_text = value.split(":")
        return 3600 * int(hours) + 60 * int(minutes) + float(seconds_text)
    return None


def rate(stream: Metadata) -> float:
    """Return the reported frame rate, or zero when it is unavailable.

    Returns:
        Frames per second, or zero.

    """
    value = stream.get("avg_frame_rate") or stream.get("r_frame_rate")
    if value is None:
        return 0.0
    try:
        return float(fractions.Fraction(value))
    except (ValueError, TypeError, ZeroDivisionError):
        return 0.0


def check_duration(original: Metadata, converted: Metadata, label: str) -> None:
    """Allow timestamp rounding and codec priming up to the configured tolerance.

    Raises:
        ValueError: The conversion changed the timeline beyond the tolerance.

    """
    before, after = duration(original), duration(converted)
    if before is not None and after is not None and abs(before - after) > TIMELINE_TOLERANCE:
        raise ValueError(f"{label} duration changed from {before:.6f} to {after:.6f} seconds")


def relative_start(stream: Metadata, container: Metadata) -> float | None:
    """Measure a stream offset from its own container origin.

    Returns:
        Offset in seconds, or None if either timestamp is missing.

    """
    start, origin = stream.get("start_time"), container.get("start_time")
    if start is None or origin is None or "N/A" in {start, origin}:
        return None
    return float(start) - float(origin)


def check_frame_count(
    original: Metadata,
    converted: Metadata,
    index: int,
    doubled: Collection[int],
    *,
    infer_bob: bool,
) -> None:
    """Require one output frame per source frame, or two for bob deinterlacing.

    Raises:
        ValueError: The output count disagrees with the deinterlacing mode.

    """
    count = int(original["nb_read_frames"])
    actual = int(converted["nb_read_frames"])
    factor = 2 if index in doubled else 1
    if infer_bob and original.get("field_order") in {"tt", "bb", "tb", "bt"}:
        old_rate, new_rate = rate(original), rate(converted)
        if old_rate > 0 and abs(new_rate / old_rate - 2) < BOB_RATE_TOLERANCE:
            factor = 2
    if count <= 0 or actual != count * factor:
        raise ValueError(f"video {index}: expected {count * factor} frames, found {actual}")


def streams_by_kind(document: ProbeResult) -> dict[str, list[Metadata]]:
    """Preserve stream order within each codec type.

    Returns:
        Ordered streams grouped by codec type.

    """
    streams: collections.defaultdict[str, list[Metadata]] = collections.defaultdict(list)
    for stream in document.get("streams", []):
        streams[stream["codec_type"]].append(stream)
    return streams


def validate(
    source: ProbeResult,
    output: ProbeResult,
    doubled: Collection[int] = (),
    *,
    infer_bob: bool = False,
) -> None:
    """Verify stream counts, audio channels, frame counts and relative timelines.

    Raises:
        ValueError: Stream preservation or timeline validation failed.

    """
    before, after = streams_by_kind(source), streams_by_kind(output)
    if not before["video"]:
        raise ValueError("source has no video stream")
    for kind, originals in before.items():
        if len(after[kind]) < len(originals):
            raise ValueError(f"missing {kind} stream")
        for index, original in enumerate(originals):
            converted = after[kind][index]
            if kind == "video":
                check_frame_count(original, converted, index, doubled, infer_bob=infer_bob)
            if kind == "audio" and original.get("channels") != converted.get("channels"):
                raise ValueError(f"audio {index}: channel count changed")
            if kind in {"video", "audio"}:
                before_offset = relative_start(original, source.get("format", {}))
                after_offset = relative_start(converted, output.get("format", {}))
                if (
                    before_offset is not None
                    and after_offset is not None
                    and abs(before_offset - after_offset) > TIMELINE_TOLERANCE
                ):
                    raise ValueError(f"{kind} {index}: start offset changed")
                check_duration(original, converted, f"{kind} {index}")
    # Matroska often omits stream durations; compare its known container timeline.
    raw = source.get("format", {}).get("format_name") in {"mpegvideo", "mjpeg"}
    if not raw:
        check_duration(source.get("format", {}), output.get("format", {}), "container")


def main() -> int:
    """Validate metadata and perform a strict decode of the completed output.

    Returns:
        Zero on success, one on validation or process failure.

    Raises:
        ValueError: An unrecognized AVI header is reported as a validation failure.

    """
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", help="original media file used as the reference")
    parser.add_argument("output", help="candidate output to probe and decode")
    parser.add_argument(
        "--double-video",
        action="append",
        type=int,
        default=[],
        help="zero-based video stream index with doubled frame rate (repeatable for bob)",
    )
    parser.add_argument(
        "--infer-bob",
        action="store_true",
        help="allow frame doubling when verifying an archived source against an existing MP4",
    )
    args = parser.parse_args()
    try:
        source, output = probe(args.source), probe(args.output)
        if (
            args.source.lower().endswith(".avi")
            and source.get("format", {}).get("format_name") != "avi"
        ):
            raise ValueError("AVI container not recognized; manual inspection required")
        validate(source, output, args.double_video, infer_bob=args.infer_bob)
        subprocess.run(
            [
                "ffmpeg",
                "-nostdin",
                "-hide_banner",
                "-v",
                "error",
                "-xerror",
                "-err_detect",
                "explode",
                "-i",
                args.output,
                "-map",
                "0:v?",
                "-map",
                "0:a?",
                "-sn",
                "-dn",
                "-f",
                "null",
                "-",
            ],
            stdout=subprocess.DEVNULL,
            check=True,
        )
    except (ValueError, TypeError, KeyError, OSError, subprocess.SubprocessError) as error:
        sys.stderr.write(f"media validation failed: {error}\n")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
