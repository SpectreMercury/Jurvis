"""视频工坊: Jurvis's front door to the video studio that runs in its own ComfyUI (~/AI-Models/ComfyUI, port 8188).

That ComfyUI holds the tuned MiniMax H3 setup (fp8 model, 8-step turbo, the optional adult LoRA, the MPS attention patch) and the
easy_page node, which owns the queue: single clips, pasted batches, and stories that the local Qwen breaks into shots and that
are joined with ffmpeg afterwards. Jurvis does not run a second copy of any of it. It builds the workflow from a few plain
choices, hands the job to that queue, and serves the finished files behind its own pairing, so the apps reach them from anywhere
Jurvis is reachable. The studio's own page at :8188/easy keeps working beside this; both see the same queue and the same videos.
"""
import asyncio
import hashlib
import hmac
import json
import os
import re
import secrets
import shutil
import time
from pathlib import Path
from urllib.parse import urlencode

import httpx
from PIL import Image

from .media import run_process

# Picture sizes by shape and quality (width, height). Multiples of 32, the shapes the model was trained on.
SIZES = {
    "wide": {"low": (608, 352), "mid": (864, 480), "high": (1344, 768)},
    "tall": {"low": (352, 608), "mid": (480, 864), "high": (768, 1344)},
    "square": {"low": (448, 448), "mid": (640, 640), "high": (1024, 1024)},
}
# Seconds the user picks -> frames at 24 fps on the model's 17k+5 grid.
FRAMES = {5: 124, 8: 192, 10: 243, 15: 362}
# What this Mac (64 GB) cannot make: high quality at 15 seconds runs out of memory.
TOO_BIG = {("high", 15)}
FILES = {
    "unet": "minimax_h3_fl2va_pruned_fp8_scaled.safetensors",
    "clip": "qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors",
    "vae": "minimax_h3_video_vae_fp16.safetensors",
    "audio_vae": "minimax_h3_audio_vae_fp32.safetensors",
    "turbo": "minimax_h3_fl2v_turbo_8step_v1.1_768p_comfyui_bf16.safetensors",
    "adult": "HMNSFW-Extreme-Realism.safetensors",
}
STEPS = 8
VIDEO_EXT = (".mp4", ".webm", ".mov")
LINK_SECONDS = 6 * 3600     # a signed video link lasts this long
SMALL_HEIGHT = 480          # the lighter copy for away from home
SMALL_BITRATE = 1_500_000   # below this the original is light enough already
GROUP = re.compile(r"^(batch|story)_(\d{4}_\d{6}_[0-9a-f]{4})$")


def workflow(shape, quality, seconds, adult):
    """The ComfyUI graph for one clip; the studio fills in the prompt, seed and file name for each shot."""
    width, height = SIZES[shape][quality]

    def node(kind, **inputs):
        return {"class_type": kind, "inputs": inputs}
    graph = {
        "unet": node("UNETLoader", unet_name=FILES["unet"], weight_dtype="default"),
        "turbo": node("LoraLoaderModelOnly", model=["unet", 0], lora_name=FILES["turbo"], strength_model=1),
        "clip": node("CLIPLoader", clip_name=FILES["clip"], type="minimax", device="default"),
        "vae": node("VAELoader", vae_name=FILES["vae"]),
        "avae": node("VAELoader", vae_name=FILES["audio_vae"]),
        "cond": node("MiniMaxH3ImageToVideo", clip=["clip", 0], vae=["vae", 0], prompt="", width=width, height=height, length=FRAMES[seconds]),
        "guider": node("BasicGuider", model=["turbo", 0], conditioning=["cond", 0]),
        "samp": node("KSamplerSelect", sampler_name="euler"),
        "sig": node("BasicScheduler", model=["turbo", 0], scheduler="simple", steps=STEPS, denoise=1),
        "noise": node("RandomNoise", noise_seed=0),
        "sample": node("SamplerCustomAdvanced", noise=["noise", 0], guider=["guider", 0], sampler=["samp", 0], sigmas=["sig", 0], latent_image=["cond", 1]),
        "decode": node("VAEDecode", samples=["sample", 0], vae=["vae", 0]),
        "adecode": node("VAEDecodeAudio", samples=["sample", 0], vae=["avae", 0]),
        "video": node("CreateVideo", images=["decode", 0], audio=["adecode", 0], fps=24),
        "save": node("SaveVideo", video=["video", 0], filename_prefix="video/easy", format="auto", **{"format.codec": "auto"}),
    }
    if adult:
        graph["adult"] = node("LoraLoaderModelOnly", model=["turbo", 0], lora_name=FILES["adult"], strength_model=1)
        graph["guider"]["inputs"]["model"] = ["adult", 0]
        graph["sig"]["inputs"]["model"] = ["adult", 0]
    return graph


def split_prompts(text):
    """One pasted block -> separate prompts: split on --- lines, else on the model's field that starts each prompt,
    else on blank lines, else one per line. The same rule as the studio page, so both count the same."""
    text = text.replace("\r", "").strip()
    if not text:
        return []
    if re.search(r"^[ \t]*(-{3,}|={3,})[ \t]*$", text, re.M):
        parts = re.split(r"^[ \t]*(?:-{3,}|={3,})[ \t]*$", text, flags=re.M)
    elif re.search(r"^\s*integrated_multimodal_description:", text, re.M):
        parts = re.split(r"(?=^\s*integrated_multimodal_description:)", text, flags=re.M)
    elif re.search(r"\n\s*\n", text):
        parts = re.split(r"\n\s*\n", text)
    else:
        parts = text.split("\n")
    return [p.strip() for p in parts if p.strip()]


class Studio:
    def __init__(self, settings):
        self.settings = settings
        self.home = Path(settings.studio_comfy).expanduser()
        self.base = f"http://127.0.0.1:{settings.studio_port}"
        self.starting = None
        # Signs the links a player opens directly (a <video> element, AVPlayer): they cannot send the pairing token as a header.
        # Made fresh at each start, so a restart of the engine ends every link handed out before it.
        self.key = secrets.token_bytes(32)
        self.shrinking = {}

    @property
    def output(self):
        return self.home / "output"

    @property
    def videos(self):
        return self.output / "video"

    def installed(self):
        return (self.home / "main.py").is_file() and (self.home / "custom_nodes/easy_page/__init__.py").is_file()

    async def call(self, method, path, body=None, timeout=20):
        async with httpx.AsyncClient(base_url=self.base, timeout=timeout, trust_env=False) as client:
            response = await client.request(method, path, json=body)
        try:
            data = response.json()
        except ValueError:
            data = {}
        if response.status_code != 200:
            raise ValueError((data.get("error") if isinstance(data, dict) else "") or f"视频工坊返回错误（{response.status_code}）")
        return data

    async def alive(self):
        try:
            async with httpx.AsyncClient(timeout=2, trust_env=False) as client:
                return (await client.get(self.base + "/easy/info")).status_code == 200
        except httpx.HTTPError:
            return False

    async def ensure(self):
        """Starts the studio's ComfyUI when it is not running. It runs on in its own session, past a restart of Jurvis,
        so a long queue is never cut off by the engine going down."""
        if await self.alive():
            return
        if not self.installed():
            raise ValueError(f"没有找到视频工坊（{self.home}），请先安装")
        if not self.starting or self.starting.done():
            self.starting = asyncio.ensure_future(self.launch())
        await asyncio.shield(self.starting)

    async def launch(self):
        log = open(self.settings.data / "logs" / "studio.log", "ab")
        env = {k: v for k, v in os.environ.items() if k not in ("PYTHONPATH", "VIRTUAL_ENV", "PYTHONHOME")}
        # 0.0.0.0: the studio's own page stays reachable from the home network, as it is when started from its desktop icon.
        process = await asyncio.create_subprocess_exec(
            str(self.home / ".venv/bin/python"), "main.py", "--listen", "0.0.0.0", "--port", str(self.settings.studio_port),
            cwd=str(self.home), env=env, stdout=log, stderr=log, stdin=asyncio.subprocess.DEVNULL, start_new_session=True)
        log.close()
        for _ in range(120):
            if process.returncode is not None:
                raise ValueError("视频工坊没能启动，详情见 data/logs/studio.log")
            if await self.alive():
                return
            await asyncio.sleep(2)
        raise ValueError("视频工坊启动超时，详情见 data/logs/studio.log")

    async def status(self):
        if not await self.alive():
            return {"running": False, "installed": self.installed(), "job": None, "queue": [], "now": time.time()}
        data = await self.call("GET", "/easy/story/status")
        return {"running": True, "installed": True, **data}

    async def start(self, body):
        mode, seconds, quality, shape = body.mode, body.seconds, body.quality, body.shape
        if (quality, seconds) in TOO_BIG:
            raise ValueError("高清最长 10 秒：高清 15 秒超出这台 Mac 的内存，做不出来")
        payload = {"style": body.style.strip(), "template": workflow(shape, quality, seconds, body.adult)}
        if mode == "story":
            if not body.text.strip():
                raise ValueError("请先写下你的故事")
            payload.update(story=body.text.strip(), count=body.count)
            path = "/easy/story/start"
        else:
            prompts = [body.text.strip()] if mode == "single" else split_prompts(body.text)
            if not prompts or not prompts[0]:
                raise ValueError("请先写一段画面描述" if mode == "single" else "请先贴入提示词")
            payload.update(prompts=prompts, join=mode == "batch" and body.join, kind="single" if mode == "single" else "batch")
            path = "/easy/batch/start"
        await self.ensure()
        return await self.call("POST", path, payload, timeout=30)

    async def stop(self):
        if not await self.alive():
            return {"ok": True, "cancelled": 0}
        return await self.call("POST", "/easy/story/stop", {})

    def path(self, relative):
        """A file inside the studio's video folder; anything else is refused."""
        root = self.videos.resolve()
        target = (self.output / relative).resolve()
        if not target.is_relative_to(root) or target.suffix.lower() not in VIDEO_EXT or not target.is_file():
            raise ValueError("视频不存在")
        return target

    def signature(self, path, small, expires):
        return hmac.new(self.key, f"{path}|{int(small)}|{expires}".encode(), hashlib.sha256).hexdigest()

    async def link(self, path, small=False):
        """A link that plays the video straight from the Mac, read in ranges, so it starts at once instead of after a whole download.
        `small` asks for the lighter copy, made once and kept; a video already light enough is given as it is."""
        self.path(path)
        if small:
            await self.small(path)
        expires = int(time.time()) + LINK_SECONDS
        return "/studio/file?" + urlencode({"path": path, "small": int(small), "expires": expires, "sig": self.signature(path, small, expires)})

    def opened(self, path, small, expires, sig):
        """The file behind a signed link, or ValueError when the link is not one of ours or has run out."""
        if expires < time.time() or not hmac.compare_digest(sig, self.signature(path, small, expires)):
            raise ValueError("链接已失效，请重新打开")
        source = self.path(path)
        if small:
            output = self.small_path(source)
            if output.exists():
                return output
        return source

    def small_path(self, source):
        return self.settings.data / "cache" / "studio-small" / (hashlib.sha1(f"{source}|{source.stat().st_mtime}".encode()).hexdigest() + ".mp4")

    async def small(self, path):
        """A 480p copy at a modest bitrate: a phone away from home starts it quickly and plays it without stalling."""
        source = self.path(path)
        output = self.small_path(source)
        if output.exists():
            return output
        probe = json.loads(await run_process([shutil.which("ffprobe") or "/opt/homebrew/bin/ffprobe", "-v", "error", "-show_entries",
                                              "format=duration,bit_rate:stream=height,codec_type", "-of", "json", str(source)]))
        height = max((s.get("height") or 0 for s in probe.get("streams", []) if s.get("codec_type") == "video"), default=0)
        if height <= SMALL_HEIGHT and int(probe.get("format", {}).get("bit_rate") or 0) <= SMALL_BITRATE:
            return source
        if path not in self.shrinking:   # two devices asking at once wait for the same copy
            self.shrinking[path] = asyncio.ensure_future(self.shrink(source, output))
        try:
            await asyncio.shield(self.shrinking[path])
        finally:
            if self.shrinking.get(path) and self.shrinking[path].done():
                self.shrinking.pop(path, None)
        return output

    async def shrink(self, source, output):
        output.parent.mkdir(parents=True, exist_ok=True)
        partial = output.with_suffix(".part.mp4")
        await run_process([shutil.which("ffmpeg") or "/opt/homebrew/bin/ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-i", str(source),
                           "-vf", f"scale=-2:'min({SMALL_HEIGHT},ih)'", "-c:v", "libx264", "-preset", "veryfast", "-crf", "28",
                           "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "96k", "-movflags", "+faststart", str(partial)], timeout=1800)
        partial.replace(output)

    def library(self, recent=None):
        """Everything the studio has made, newest first, as groups: a single clip, or a batch / story with its clips and,
        when they were joined, the joined film. Read from the folder, so videos made from the studio's page appear too."""
        folder = self.videos
        if not folder.is_dir():
            return []
        try:
            texts = json.loads((folder / "easy_index.json").read_text())
        except (OSError, ValueError):
            texts = {}
        # Prompts and titles of clips, from the jobs the studio still remembers (it keeps the last twenty).
        shots = {}
        for job in recent or []:
            for n, shot in enumerate(job.get("shots") or [], 1):
                shots[(job["id"], n)] = shot
        groups = {}
        items = []
        for entry in folder.iterdir():
            if entry.is_file() and entry.suffix.lower() in VIDEO_EXT:
                match = GROUP.match(entry.stem)
                if match:
                    group = groups.setdefault(match.group(2), {"id": match.group(2), "kind": match.group(1), "clips": []})
                    group["film"] = self.item(entry, texts)
                else:
                    items.append({"id": entry.stem, "kind": "single", "film": self.item(entry, texts), "clips": [], "time": entry.stat().st_mtime})
            elif entry.is_dir():
                match = GROUP.match(entry.name)
                if not match:
                    continue
                group = groups.setdefault(match.group(2), {"id": match.group(2), "kind": match.group(1), "clips": [], "film": None})
                for clip in entry.iterdir():
                    number = re.match(r"shot_(\d+)_", clip.name)
                    if not number or clip.suffix.lower() not in VIDEO_EXT:
                        continue
                    n = int(number.group(1))
                    shot = shots.get((group["id"], n), {})
                    saved = texts.get(f"{entry.name}/{clip.name}", "")
                    title, _, rest = saved.partition("｜") if group["kind"] == "story" and "｜" in saved else ("", "", saved)
                    group["clips"].append({**self.item(clip, {}), "n": n, "title": shot.get("title") or title or f"第 {n} 段",
                                           "text": shot.get("prompt") or rest})
                group["clips"].sort(key=lambda c: (c["n"], c["path"]))
        for group in groups.values():
            group.setdefault("film", None)
            group["text"] = (group["film"] or {}).get("text", "")
            group["time"] = max([c["time"] for c in group["clips"]] + ([group["film"]["time"]] if group["film"] else []), default=0)
        for item in items:
            item["text"] = item["film"]["text"]
        result = [g for g in [*items, *groups.values()] if g.get("film") or g["clips"]]
        return sorted(result, key=lambda g: g["time"], reverse=True)

    def item(self, path, texts):
        stat = path.stat()
        return {"path": str(path.relative_to(self.output)), "size": stat.st_size, "time": stat.st_mtime, "text": texts.get(path.name, "")}

    async def thumbnail(self, relative, size):
        """A WebP of the video's first frame, kept on disk once made; lists show these, not the videos themselves."""
        source = self.path(relative)
        folder = self.settings.data / "cache" / "studio"
        folder.mkdir(parents=True, exist_ok=True)
        key = re.sub(r"[^\w.-]", "_", relative) + f"-{int(source.stat().st_mtime)}-{size}.webp"
        output = folder / key
        if output.exists():
            return output
        ffmpeg = shutil.which("ffmpeg") or "/opt/homebrew/bin/ffmpeg"
        frame = folder / (key + ".png")
        await run_process([ffmpeg, "-hide_banner", "-loglevel", "error", "-y", "-ss", "0.5", "-i", str(source), "-frames:v", "1", str(frame)])

        def shrink():
            with Image.open(frame) as image:
                image = image.convert("RGB")
                image.thumbnail((size, size), Image.Resampling.LANCZOS)
                partial = folder / (key + ".part")
                image.save(partial, format="WEBP", quality=80)
                partial.replace(output)
        try:
            await asyncio.to_thread(shrink)
        finally:
            frame.unlink(missing_ok=True)
        return output
