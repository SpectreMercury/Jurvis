"""视频工坊: the workflow it builds, how pasted prompts split, what the library shows, and that it serves nothing outside its folder."""
import json
import subprocess
import pytest
from fastapi.testclient import TestClient
from engine.app import create_app
from engine.config import Settings
from engine.studio import FRAMES, Studio, split_prompts, workflow


@pytest.fixture
def studio_home(tmp_path):
    home = tmp_path / "comfy"
    (home / "output/video").mkdir(parents=True)
    return home


@pytest.fixture
def client(tmp_path, studio_home):
    # A port nothing listens on: the studio counts as not running.
    app = create_app(Settings(data=tmp_path / "data", studio_comfy=str(studio_home), studio_port=1), run_worker=False)
    with TestClient(app) as c:
        c.headers["Authorization"] = "Bearer " + app.state.security.local_token
        yield c


def clip(path, seconds=1):
    path.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", f"testsrc=size=64x48:rate=24:duration={seconds}",
                    "-pix_fmt", "yuv420p", str(path)], check=True)


def test_workflow_sizes_lengths_and_adult_lora():
    graph = workflow("tall", "mid", 10, False)
    assert (graph["cond"]["inputs"]["width"], graph["cond"]["inputs"]["height"]) == (480, 864)
    assert graph["cond"]["inputs"]["length"] == FRAMES[10] == 243
    assert graph["guider"]["inputs"]["model"] == ["turbo", 0] and "adult" not in graph
    adult = workflow("wide", "low", 5, True)
    assert adult["guider"]["inputs"]["model"] == adult["sig"]["inputs"]["model"] == ["adult", 0]
    assert {"cond", "noise", "save"} <= set(adult)  # what the studio fills in for each shot


def test_pasted_prompts_split_like_the_studio_page():
    assert split_prompts("a\nb\nc") == ["a", "b", "c"]
    assert split_prompts("a\nstill a\n\nb") == ["a\nstill a", "b"]
    assert split_prompts("one\n\ntwo\n---\nthree") == ["one\n\ntwo", "three"]
    model = "integrated_multimodal_description: x\n\noverall_soundscape: y\nintegrated_multimodal_description: z"
    assert len(split_prompts(model)) == 2


def test_high_quality_fifteen_seconds_is_refused(client):
    r = client.post("/api/studio/jobs", json={"mode": "single", "text": "rain", "quality": "high", "seconds": 15})
    assert r.status_code == 400 and "高清" in r.json()["detail"]
    assert client.post("/api/studio/jobs", json={"mode": "single", "text": "rain", "seconds": 7}).status_code == 422


def test_library_groups_files_and_serves_only_videos(client, studio_home):
    video = studio_home / "output/video"
    clip(video / "easy_00001_.mp4")
    clip(video / "batch_1204_101010_abcd/shot_02_00001_.mp4")
    clip(video / "batch_1204_101010_abcd/shot_01_00001_.mp4")
    clip(video / "batch_1204_101010_abcd.mp4")
    clip(video / "story_1204_111111_beef/shot_01_00001_.mp4")
    (video / "easy_index.json").write_text(json.dumps({"easy_00001_.mp4": "a cat", "story_1204_111111_beef/shot_01_00001_.mp4": "雨中｜rain falls"}))
    (studio_home / "output/secret.txt").write_text("no")
    state = client.get("/api/studio").json()
    assert state["running"] is False
    groups = {g["id"]: g for g in state["videos"]}
    assert groups["easy_00001_"]["kind"] == "single" and groups["easy_00001_"]["text"] == "a cat"
    batch = groups["1204_101010_abcd"]
    assert batch["film"]["path"] == "video/batch_1204_101010_abcd.mp4" and [c["n"] for c in batch["clips"]] == [1, 2]
    story = groups["1204_111111_beef"]
    assert story["film"] is None and story["clips"][0]["title"] == "雨中" and story["clips"][0]["text"] == "rain falls"
    r = client.get("/api/studio/file", params={"path": batch["clips"][0]["path"]})
    assert r.status_code == 200 and r.headers["content-type"] == "video/mp4"
    assert client.get("/api/studio/file", params={"path": "secret.txt"}).status_code == 404
    assert client.get("/api/studio/file", params={"path": "../../etc/passwd"}).status_code == 404
    thumb = client.get("/api/studio/thumbnail", params={"path": "video/easy_00001_.mp4", "size": 320})
    assert thumb.status_code == 200 and thumb.headers["content-type"] == "image/webp"


def test_stop_when_the_studio_is_not_running(client):
    assert client.post("/api/studio/stop").json() == {"ok": True, "cancelled": 0}
