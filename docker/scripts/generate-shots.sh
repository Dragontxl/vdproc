#!/bin/bash

set -e

export AWS_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID"
export AWS_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY"

echo "=== Phase 5: Shot Generation ==="
echo "Task ID: $TASK_ID"
echo "AI Account ID: $AI_ACCOUNT_ID"
echo "Output FPS: $OUTPUT_FPS"

WORK_DIR="/tmp/$TASK_ID"
mkdir -p "$WORK_DIR"
cd "$WORK_DIR"

LOG_FILE="/tmp/generate-shots.log"
exec 1> >(tee -a "$LOG_FILE")
exec 2>&1

# Hugging Face Space 调用凭证：HF_TOKENS 支持多个 token（换行/逗号/分号/空格分隔），兼容单个 HF_TOKEN
HF_TOKENS="${HF_TOKENS:-${HF_TOKEN:-}}"
if [ -z "${HF_TOKENS//[[:space:]]/}" ]; then
    echo "Error: HF_TOKENS not set (provide one or more Hugging Face tokens)"
    exit 1
fi
HF_TOKEN_COUNT=$(printf '%s\n' "$HF_TOKENS" | tr ',; \t\r' '\n\n\n\n\n' | sed '/^$/d' | sort -u | wc -l | tr -d ' ')
if [ "${HF_TOKEN_COUNT:-0}" -eq 0 ]; then
    echo "Error: HF_TOKENS contains no usable token"
    exit 1
fi
export HF_TOKENS
echo "HF tokens available: $HF_TOKEN_COUNT (values hidden)"

echo "Downloading analysis result..."
aws s3 cp "s3://$R2_BUCKET_NAME/${TASK_ID}/analysis_result.json" "./analysis_result.json" \
    --endpoint-url "$R2_ENDPOINT_URL"

RESULT=$(cat ./analysis_result.json)
SHOT_COUNT=$(echo "$RESULT" | jq -r '.storyboards | length')

echo "Found $SHOT_COUNT shots to generate"

mkdir -p ./generated_shots
mkdir -p ./voice-over

echo "Syncing existing generated shots from R2 (reuse across retries/cancellations)..."
aws s3 sync "s3://$R2_BUCKET_NAME/${TASK_ID}/generated_shots" "./generated_shots" \
    --endpoint-url "$R2_ENDPOINT_URL" || true
echo "Syncing existing voice-over clips from R2..."
aws s3 sync "s3://$R2_BUCKET_NAME/${TASK_ID}/voice-over" "./voice-over" \
    --endpoint-url "$R2_ENDPOINT_URL" || true
REUSE_EXISTING_SHOTS=${REUSE_EXISTING_SHOTS:-true}
echo "REUSE_EXISTING_SHOTS=$REUSE_EXISTING_SHOTS"

MAX_CONCURRENT=${MAX_CONCURRENT:-2}
if [ -z "$MAX_CONCURRENT" ] || [ "$MAX_CONCURRENT" -lt 1 ] 2>/dev/null; then
    MAX_CONCURRENT=2
fi
EFFECTIVE_CONCURRENCY=$(( HF_TOKEN_COUNT < MAX_CONCURRENT ? HF_TOKEN_COUNT : MAX_CONCURRENT ))

echo "Available HF tokens: $HF_TOKEN_COUNT"
echo "HF Space: ${HF_SPACE_ID:-linoyts/LTX-2-3-First-Last-Frame}"
echo "Max concurrent (from GitHub accounts): $MAX_CONCURRENT"
echo "Effective concurrency: $EFFECTIVE_CONCURRENCY"

notify_subtask() {
    local action="$1"
    local shot_index="$2"
    local status="$3"
    local output_path="$4"
    local error_msg="$5"
    
    if [ -z "$CALLBACK_URL" ]; then
        return
    fi
    
    local r2_public_url="${R2_PUBLIC_URL:-https://aivideobucket.ldragon.xyz}"
    local first_frame_url="${r2_public_url}/${TASK_ID}/ai_shot_frames/shot_${shot_index}_first.png"
    if [ "$shot_index" -gt 0 ]; then
        first_frame_url="${r2_public_url}/${TASK_ID}/ai_shot_frames/shot_$((shot_index - 1))_last.png"
    fi
    local last_frame_url="${r2_public_url}/${TASK_ID}/ai_shot_frames/shot_${shot_index}_last.png"
    
    local payload="{\"task_id\":\"$TASK_ID\",\"phase\":\"GENERATE_SHOTS\",\"subtask_index\":$shot_index"
    
    if [ "$action" = "create" ]; then
        payload="$payload,\"subtask_type\":\"shot\",\"input_path\":\"$first_frame_url|$last_frame_url\",\"metadata\":\"{\\\"shot_index\\\":$shot_index}\"}"
        curl -s --connect-timeout 10 --max-time 30 -X POST "$CALLBACK_URL/subtask/create" \
            -H "Content-Type: application/json" \
            -H "X-Callback-Signature: $CALLBACK_SECRET" \
            -d "$payload" > /dev/null 2>&1 || true
    elif [ "$action" = "update" ]; then
        payload="$payload,\"status\":\"$status\""
        if [ -n "$output_path" ]; then
            payload="$payload,\"output_path\":\"$output_path\""
        fi
        if [ -n "$error_msg" ]; then
            payload="$payload,\"error_msg\":\"$(echo "$error_msg" | sed 's/"/\\"/g')\""
        fi
        payload="$payload}"
        curl -s --connect-timeout 10 --max-time 30 -X POST "$CALLBACK_URL/subtask/update" \
            -H "Content-Type: application/json" \
            -H "X-Callback-Signature: $CALLBACK_SECRET" \
            -d "$payload" > /dev/null 2>&1 || true
    fi
}

export -f notify_subtask

MAX_ROUNDS=3
if [ -n "$SUBTASK_INDEX" ]; then
    MAX_ROUNDS=1
fi
PENDING_FILE="/tmp/pending_indices.txt"
MISSING_FILE="/tmp/missing_indices.txt"

if [ -n "$SUBTASK_INDEX" ]; then
    echo "Running as subtask: Shot index $SUBTASK_INDEX"
    echo "$SUBTASK_INDEX" > "$PENDING_FILE"
else
    seq -s, 0 $((SHOT_COUNT - 1)) > "$PENDING_FILE"
fi

report_progress() {
    local round=$1
    local processed=$2
    local total=$SHOT_COUNT
    local failed=$3
    local message="第${round}轮: 已完成 ${processed}/${total} 个分镜"
    if [ "$failed" -gt 0 ]; then
        message="${message}, ${failed}个失败待重试"
    fi
    echo "Reporting progress: $message"
    set +e
    curl -s --connect-timeout 10 --max-time 30 -X POST "$CALLBACK_URL/progress" \
        -H "Content-Type: application/json" \
        -H "X-Callback-Signature: $CALLBACK_SECRET" \
        -d "{\"task_id\":\"$TASK_ID\",\"phase\":\"GENERATE_SHOTS\",\"processed_count\":$processed,\"total_count\":$total,\"failed_count\":$failed,\"message\":\"$message\"}" > /dev/null 2>&1
    set -e
}

for round in $(seq 1 $MAX_ROUNDS); do
    PENDING_INDICES=$(cat "$PENDING_FILE")
    if [ -z "$PENDING_INDICES" ]; then
        echo "All shots completed at round $((round - 1))"
        break
    fi

    echo "=== Round $round/$MAX_ROUNDS: Processing shots [$PENDING_INDICES] ==="

    export PENDING_INDICES
    export EFFECTIVE_CONCURRENCY

    python3 << 'PYTHON_SCRIPT'
import json
import os
import sys
import time
import re
import shutil
import inspect
import urllib.request
import urllib.error
import ssl
import threading
import random
from concurrent.futures import ThreadPoolExecutor, as_completed

ssl._create_default_https_context = ssl._create_unverified_context


task_id = os.environ.get('TASK_ID')
pending_indices_str = os.environ.get('PENDING_INDICES', '')

try:
    from gradio_client import Client, handle_file
except ImportError as e:
    print(f"FATAL: gradio_client is not installed: {e}")
    sys.exit(1)

with open('./analysis_result.json', 'r') as f:
    result = json.load(f)

storyboards = result.get('storyboards', [])

if pending_indices_str:
    pending_indices = [int(x) for x in pending_indices_str.split(',') if x.strip()]
else:
    pending_indices = list(range(len(storyboards)))

def parse_time(time_str):
    parts = time_str.split(':')
    h = int(parts[0])
    m = int(parts[1])
    s_parts = parts[2].split('.')
    s = int(s_parts[0])
    ms = int(s_parts[1]) if len(s_parts) > 1 else 0
    return h * 3600 + m * 60 + s + ms / 1000

raw_tokens = (os.environ.get('HF_TOKENS') or os.environ.get('HF_TOKEN') or '').strip()
hf_tokens = []
_seen_tokens = set()
for _tok in re.split(r'[,;\s]+', raw_tokens):
    _tok = _tok.strip()
    if _tok and _tok not in _seen_tokens:
        _seen_tokens.add(_tok)
        hf_tokens.append(_tok)
del _seen_tokens
if not hf_tokens:
    print("FATAL: no Hugging Face tokens found in HF_TOKENS/HF_TOKEN")
    sys.exit(1)

HF_SPACE_ID = os.environ.get('HF_SPACE_ID', '').strip() or 'linoyts/LTX-2-3-First-Last-Frame'
try:
    HF_VIDEO_WIDTH = int(os.environ.get('HF_VIDEO_WIDTH', '1280'))
    HF_VIDEO_HEIGHT = int(os.environ.get('HF_VIDEO_HEIGHT', '704'))
except ValueError:
    HF_VIDEO_WIDTH, HF_VIDEO_HEIGHT = 1280, 704
HF_VIDEO_SEED = int(os.environ.get('HF_VIDEO_SEED', '42'))
HF_VIDEO_SEED_RANDOM = os.environ.get('HF_VIDEO_RANDOMIZE_SEED', 'false').lower() == 'true'
HF_ENHANCE_PROMPT = os.environ.get('HF_ENHANCE_PROMPT', 'false').lower() == 'true'

token_locks = [threading.Lock() for _ in hf_tokens]
exhausted_tokens = set()
exhausted_lock = threading.Lock()
client_cache = [None] * len(hf_tokens)
client_lock = threading.Lock()

RETRY_MAX = int(os.environ.get('HF_RETRY_MAX', '3'))
SERVER_BACKOFF_BASE = float(os.environ.get('HF_RETRY_BACKOFF_BASE', '20'))
SERVER_BACKOFF_MAX = float(os.environ.get('HF_RETRY_BACKOFF_MAX', '120'))

TOKEN_ERROR_MARKERS = (
    'quota', 'zerogpu', 'exceeded your', '401', 'unauthorized', 'invalid token',
    'token is invalid', 'invalid credentials', 'forbidden', '403', 'authenticate',
)

def _is_token_error(msg):
    m = (msg or '').lower()
    return any(k in m for k in TOKEN_ERROR_MARKERS)

def _make_client(token):
    kwargs = {'verbose': False}
    try:
        params = inspect.signature(Client.__init__).parameters
    except (TypeError, ValueError):
        params = {}
    token_kw = next((name for name in ('token', 'hf_token') if name in params), None)
    if token_kw:
        kwargs[token_kw] = token
    return Client(HF_SPACE_ID, **kwargs)

def _get_client(idx):
    with client_lock:
        cached = client_cache[idx]
    if cached is not None:
        return cached
    client = _make_client(hf_tokens[idx])
    with client_lock:
        client_cache[idx] = client
    return client

def _extract_video_path(res):
    if res is None:
        return None
    if isinstance(res, str):
        return res if os.path.isfile(res) else None
    if isinstance(res, dict):
        for key in ('video', 'path', 'value', 'name'):
            found = _extract_video_path(res.get(key))
            if found:
                return found
        return None
    if isinstance(res, (list, tuple)):
        return _extract_video_path(res[0]) if res else None
    return None

def _download_frame(url, local_path):
    if os.path.exists(local_path) and os.path.getsize(local_path) > 0:
        return True
    os.makedirs(os.path.dirname(local_path), exist_ok=True)
    for attempt in range(1, 4):
        try:
            req = urllib.request.Request(url, headers={'User-Agent': 'ai-video-processor/1.0'})
            with urllib.request.urlopen(req, timeout=120) as resp, open(local_path, 'wb') as out:
                shutil.copyfileobj(resp, out)
            if os.path.exists(local_path) and os.path.getsize(local_path) > 0:
                return True
            print(f"  Frame download empty ({attempt}/3): {url}")
        except Exception as e:
            print(f"  Frame download failed ({attempt}/3): {str(e)}")
        if attempt < 3:
            time.sleep(3)
    return False

def generate_video(start_index, image_urls, prompt, shot_index, duration_seconds, output_fps):
    custom_prompt = os.environ.get('CUSTOM_PROMPT', '').strip()
    if custom_prompt:
        full_prompt = custom_prompt
        print(f"  Shot {shot_index}: Using custom prompt")
    else:
        full_prompt = prompt

    # LTX-2-3-First-Last-Frame Space 的 duration 滑条范围是 1-10 秒
    duration = max(1.0, min(10.0, float(duration_seconds or 1.0)))
    duration = round(duration, 2)

    first_frame_url = image_urls[0] if len(image_urls) > 0 else ''
    last_frame_url = image_urls[1] if len(image_urls) > 1 else first_frame_url
    if not first_frame_url:
        print(f"  Shot {shot_index}: Error: missing first frame URL")
        return None

    input_dir = f'./input_frames/shot_{shot_index}'
    first_local = os.path.join(input_dir, 'first.png')
    last_local = os.path.join(input_dir, 'last.png')
    if not _download_frame(first_frame_url, first_local):
        print(f"  Shot {shot_index}: Failed to download first frame")
        return None
    if last_frame_url:
        if not _download_frame(last_frame_url, last_local):
            print(f"  Shot {shot_index}: Failed to download last frame, falling back to first frame")
            last_local = first_local
    else:
        last_local = first_local

    print(f"  Shot {shot_index}: Duration: {duration_seconds:.3f}s -> HF duration: {duration}s")
    print(f"  Shot {shot_index}: Output size: {HF_VIDEO_WIDTH}x{HF_VIDEO_HEIGHT}, seed={HF_VIDEO_SEED}")
    print(f"  Shot {shot_index}: Prompt length: {len(full_prompt)} characters")
    print(f"  Shot {shot_index}: Prompt preview (first 500 chars): {full_prompt[:500]}...")
    print(f"  Shot {shot_index}: first_frame set: {bool(first_frame_url)}, last_frame set: {bool(last_frame_url)}")

    n = len(hf_tokens)
    candidates = [(start_index + offset) % n for offset in range(n)]
    tried_tokens = set()

    while True:
        with exhausted_lock:
            unavailable = exhausted_tokens | tried_tokens
        avail_order = [c for c in candidates if c not in unavailable]
        if not avail_order:
            print(f"  Shot {shot_index}: No usable HF tokens left (exhausted/tried)")
            return None

        chosen = None
        for c in avail_order:
            if token_locks[c].acquire(blocking=False):
                chosen = c
                break
        if chosen is None:
            wait_c = avail_order[0]
            token_locks[wait_c].acquire()
            token_locks[wait_c].release()
            continue

        cand = chosen
        lock = token_locks[cand]
        try:
            with exhausted_lock:
                if cand in exhausted_tokens:
                    continue
            print(f"  Shot {shot_index}: Using HF token index {cand}/{n}")
            result_path = None
            token_dead = False
            for attempt in range(RETRY_MAX):
                try:
                    client = _get_client(cand)
                    print(f"  Shot {shot_index}: Attempt {attempt+1}/{RETRY_MAX} - calling HF Space {HF_SPACE_ID} /generate_video")
                    res = client.predict(
                        first_image=handle_file(first_local),
                        last_image=handle_file(last_local),
                        input_audio=None,
                        prompt=full_prompt,
                        duration=float(duration),
                        enhance_prompt=HF_ENHANCE_PROMPT,
                        seed=float(HF_VIDEO_SEED),
                        randomize_seed=HF_VIDEO_SEED_RANDOM,
                        height=int(HF_VIDEO_HEIGHT),
                        width=int(HF_VIDEO_WIDTH),
                        api_name='/generate_video',
                    )
                    result_path = _extract_video_path(res)
                    if result_path:
                        break
                    print(f"  Shot {shot_index}: Attempt {attempt+1}/{RETRY_MAX} returned no video: {str(res)[:200]}")
                    if attempt < RETRY_MAX - 1:
                        backoff = min(SERVER_BACKOFF_MAX, SERVER_BACKOFF_BASE * (2 ** attempt)) + random.uniform(0, 5)
                        print(f"  Shot {shot_index}: empty result, waiting {backoff:.0f}s before retry...")
                        time.sleep(backoff)
                except Exception as e:
                    err = str(e)
                    print(f"  Shot {shot_index}: Attempt {attempt+1}/{RETRY_MAX} failed: {err[:500]}")
                    if _is_token_error(err):
                        token_dead = True
                        break
                    if attempt < RETRY_MAX - 1:
                        backoff = min(SERVER_BACKOFF_MAX, SERVER_BACKOFF_BASE * (2 ** attempt)) + random.uniform(0, 5)
                        print(f"  Shot {shot_index}: transient error, waiting {backoff:.0f}s before retry...")
                        time.sleep(backoff)
            if result_path:
                print(f"  Shot {shot_index}: HF Space returned video: {result_path}")
                return result_path
            if token_dead:
                with exhausted_lock:
                    exhausted_tokens.add(cand)
                print(f"  Shot {shot_index}: HF token index {cand} exhausted/rejected (quota or auth), trying next token")
                continue
            tried_tokens.add(cand)
            print(f"  Shot {shot_index}: HF token index {cand} failed after retries, trying next token")
        finally:
            lock.release()

def notify_subtask_python(action, shot_index, status='', output_path='', error_msg=''):
    import subprocess
    callback_url = os.environ.get('CALLBACK_URL', '')
    callback_secret = os.environ.get('CALLBACK_SECRET', '')
    task_id_env = os.environ.get('TASK_ID', '')
    
    if not callback_url:
        return
    
    cmd = ['bash', '-c', f'notify_subtask "{action}" "{shot_index}" "{status}" "{output_path}" "{error_msg}"']
    try:
        subprocess.run(cmd, check=False, capture_output=True)
    except Exception as e:
        print(f"  Shot {shot_index}: Failed to notify subtask: {str(e)}")

def _align_mtime_to_r2(local_path, bucket, key, endpoint):
    # 上传成功后把本地 mtime 对齐到 R2 的 LastModified，
    # 让收尾的 aws s3 sync 判定为"无变更"而跳过重复上传。
    import subprocess
    try:
        r = subprocess.run(
            ['aws', 's3api', 'head-object', '--bucket', bucket, '--key', key,
             '--endpoint-url', endpoint, '--output', 'text', '--query', 'LastModified'],
            capture_output=True, text=True
        )
        if r.returncode == 0 and r.stdout.strip():
            import datetime
            dt = datetime.datetime.fromisoformat(r.stdout.strip().replace('Z', '+00:00'))
            ts = dt.timestamp()
            os.utime(local_path, (ts, ts))
    except Exception:
        pass

def upload_to_r2(local_path, shot_index, subdir='generated_shots'):
    import subprocess
    bucket = os.environ.get('R2_BUCKET_NAME', '')
    endpoint = os.environ.get('R2_ENDPOINT_URL', '')
    if not bucket or not endpoint:
        print(f"  Shot {shot_index}: Error: R2_BUCKET_NAME/R2_ENDPOINT_URL not set")
        return False

    key = f"s3://{bucket}/{task_id}/{subdir}/shot_{shot_index}.mp4"
    key_without_scheme = f"{task_id}/{subdir}/shot_{shot_index}.mp4"
    max_attempts = 3
    for attempt in range(1, max_attempts + 1):
        try:
            result = subprocess.run(
                ['aws', 's3', 'cp', local_path, key, '--endpoint-url', endpoint],
                capture_output=True, text=True
            )
            if result.returncode == 0:
                print(f"  Shot {shot_index}: Uploaded to R2: {key}")
                _align_mtime_to_r2(local_path, bucket, key_without_scheme, endpoint)
                return True
            print(f"  Shot {shot_index}: R2 upload attempt {attempt}/{max_attempts} failed: {result.stderr.strip()}")
        except Exception as e:
            print(f"  Shot {shot_index}: R2 upload attempt {attempt}/{max_attempts} error: {str(e)}")
        if attempt < max_attempts:
            time.sleep(5)
    return False

def exists_in_r2(shot_index, subdir):
    import subprocess
    bucket = os.environ.get('R2_BUCKET_NAME', '')
    endpoint = os.environ.get('R2_ENDPOINT_URL', '')
    if not bucket or not endpoint:
        return False

    key = f"{task_id}/{subdir}/shot_{shot_index}.mp4"
    try:
        result = subprocess.run(
            ['aws', 's3api', 'head-object', '--bucket', bucket, '--key', key, '--endpoint-url', endpoint],
            capture_output=True, text=True
        )
        return result.returncode == 0
    except Exception as e:
        print(f"  Shot {shot_index}: R2 head-object check failed for {key}: {str(e)}")
        return False

def process_shot(shot_index):
    shot = storyboards[shot_index]
    start_time = shot.get('start_time', '00:00:00.000')
    end_time = shot.get('end_time', '00:00:00.000')
    start_sec = parse_time(start_time)
    end_sec = parse_time(end_time)
    duration = end_sec - start_sec

    print(f"Processing shot {shot_index}: {start_time} - {end_time} (duration={duration:.3f}s)")
    notify_subtask_python("create", shot_index)

    import time
    callback_url = os.environ.get('CALLBACK_URL', 'https://ai-video.ldragon.xyz/api/v1/callback')
    api_base = callback_url.replace('/api/v1/callback', '') if '/api/v1/callback' in callback_url else callback_url
    cache_buster = int(time.time())
    first_frame_url = f"{api_base}/api/v1/files/preview/shot_{shot_index}_first.png?prefix={task_id}/ai_shot_frames/&no_cache=true&t={cache_buster}"
    last_frame_url = f"{api_base}/api/v1/files/preview/shot_{shot_index}_last.png?prefix={task_id}/ai_shot_frames/&no_cache=true&t={cache_buster}"

    print(f"First frame URL: {first_frame_url}")
    print(f"Last frame URL: {last_frame_url}")

    characters_present = shot.get('characters_present', [])
    dialogues = shot.get('dialogues', [])
    scene_desc = shot.get('scene_description', '')
    camera_movement = shot.get('camera_movement', '')

    video_summary = result.get('video_summary', '')

    global_characters = result.get('characters', [])
    char_map = {c.get('role_id'): c for c in global_characters}

    first_keyframe_chars = shot.get('first_keyframe_characters', [])
    last_keyframe_chars = shot.get('last_keyframe_characters', [])
    
    first_positions = {c.get('role_id'): (c.get('x', 0.5), c.get('y', 0.3)) for c in first_keyframe_chars}
    last_positions = {c.get('role_id'): (c.get('x', 0.5), c.get('y', 0.3)) for c in last_keyframe_chars}

    # 角色描述以"关键帧实测可见角色"为准：模型只看得到首尾帧，描述画面里不存在的人
    # 会导致它凭空生成多余人物，或把台词安到不该出现的人身上。
    measured_roles = set()
    for kc in first_keyframe_chars + last_keyframe_chars:
        r = kc.get('role_id')
        if r:
            measured_roles.add(r)
    measured_any = bool(first_keyframe_chars or last_keyframe_chars)
    description_roles = []
    if measured_any:
        for role_id in characters_present:
            if role_id in measured_roles:
                description_roles.append(role_id)
        for role_id in sorted(measured_roles):
            if role_id not in description_roles:
                description_roles.append(role_id)
    else:
        description_roles = list(characters_present)

    character_descriptions = []
    for role_id in description_roles:
        char = char_map.get(role_id)
        if char:
            char_name = char.get('name', '')
            if char_name:
                label = char_name
                voice = (char.get('voice_timbre') or '').strip()
                if voice:
                    label = f"{char_name}（音色：{voice}）"
                if role_id in first_positions:
                    x, y = first_positions[role_id]
                    x_desc = "左侧" if x < 0.3 else ("右侧" if x > 0.7 else "中央")
                    y_desc = "上方" if y < 0.3 else ("下方" if y > 0.7 else "中间")
                    character_descriptions.append(f"{label}位于首帧画面{x_desc}{y_desc}")
                elif role_id in last_positions:
                    x, y = last_positions[role_id]
                    x_desc = "左侧" if x < 0.3 else ("右侧" if x > 0.7 else "中央")
                    y_desc = "上方" if y < 0.3 else ("下方" if y > 0.7 else "中间")
                    character_descriptions.append(f"{label}位于尾帧画面{x_desc}{y_desc}")
                else:
                    character_descriptions.append(label)
            else:
                character_descriptions.append(role_id)
        else:
            character_descriptions.append(role_id)

    visible_roles = set()
    for kc in (shot.get('first_keyframe_characters') or []) + (shot.get('last_keyframe_characters') or []):
        r = kc.get('role_id')
        if r:
            visible_roles.add(r)
    measured_any = bool(shot.get('first_keyframe_characters') or shot.get('last_keyframe_characters'))
    present_roles = set(shot.get('characters_present') or [])
    use_source_audio = bool(shot.get('use_source_audio'))
    print(f"  Shot {shot_index}: 画外音判定[present={sorted(present_roles)}, visible={sorted(visible_roles)}, measured={measured_any}, use_source_audio={use_source_audio}]")

    def resolve_line(d):
        speaker = d.get('speaker', '')
        text = d.get('text', '')
        if not text or text == 'null':
            return None
        role_id = speaker if speaker in char_map else None
        if role_id is None and speaker and speaker != 'NARRATOR' and speaker != 'null':
            for c in char_map.values():
                if c.get('name') == speaker:
                    role_id = c.get('role_id')
                    break
        speaker_name = speaker
        if role_id and char_map.get(role_id) and char_map[role_id].get('name'):
            speaker_name = char_map[role_id]['name']
        is_narrator = speaker == 'NARRATOR' or role_id == 'NARRATOR'
        off_screen = is_narrator
        if not is_narrator and role_id:
            if measured_any and role_id in present_roles and role_id not in visible_roles:
                off_screen = True
            elif role_id not in present_roles:
                off_screen = True
        return speaker_name, text, off_screen

    on_lines, all_lines = [], []
    if dialogues and isinstance(dialogues, list):
        for d in dialogues:
            res = resolve_line(d)
            if not res:
                continue
            speaker_name, text, off_screen = res
            # 台词只保留"说话人+声音提示+引号内台词"；承接说明等元信息不能进入提示词，
            # 否则音视频模型会把提示词里的说明性文字也当成台词朗读出来。
            voice = ''
            role_id = d.get('speaker') if d.get('speaker') in char_map else None
            if role_id is None:
                for c in char_map.values():
                    if c.get('name') == speaker_name:
                        role_id = c.get('role_id')
                        break
            if role_id and char_map.get(role_id):
                voice = (char_map[role_id].get('voice_timbre') or '').strip()
            label = '旁白' if speaker_name == 'NARRATOR' else speaker_name
            if voice:
                line = f"{label}（声音：{voice}）：“{text}”"
            else:
                line = f"{label}：“{text}”"
            all_lines.append(line)
            if not off_screen:
                on_lines.append(line)
            print(f"    {speaker_name}: {'画外音' if off_screen else '画面内'}")

    subtitles_on = "；".join(on_lines)
    subtitles_all = "；".join(all_lines)

    def build_main_prompt(subtitles_str):
        if subtitles_str.strip():
            dialogue_block = (
                "只朗读下面引号内的台词，引号外的角色名、声音说明和本提示中的其他所有文字都绝对不要朗读，"
                "也不要添加旁白、解说或额外台词；口型必须与引号内台词的发音和节奏精确同步。\n"
                f"{subtitles_str}"
            )
        else:
            dialogue_block = "本分镜没有任何台词：不要生成任何人声、说话声、旁白，也不要出现说话的口型，只保留环境音效。"
        return f"""固定机位：从首帧到尾帧，机位、拍摄角度、焦距、景别与构图完全保持不变，绝对禁止推拉摇移、缩放、旋转或平移；只允许人物自身的动作、表情和口型在两帧之间自然过渡。
画面范围：只允许出现首帧和尾帧中已经存在的人物、物体与背景，绝对不要新增多余人物、物体或背景，也不要改变人物外观和景别。
画面文字：画面上不要出现任何文字、标题、数字或水印，台词只用声音表达，不要显示在画面上。
{dialogue_block}"""

    token_index = shot_index % len(hf_tokens)
    output_fps = int(os.environ.get('OUTPUT_FPS', 24))

    print(f"Shot {shot_index}: Starting with HF token index {token_index}")
    print(f"Shot {shot_index}: Duration: {duration:.3f}s, Target frames: {int(duration * output_fps)}")

    notify_subtask_python("update", shot_index, "PROCESSING")

    reuse_existing = os.environ.get('REUSE_EXISTING_SHOTS', 'true').lower() != 'false'
    existing_gen = f'./generated_shots/shot_{shot_index}.mp4'
    existing_vo = f'./voice-over/shot_{shot_index}.mp4'

    if reuse_existing and os.path.exists(existing_gen) and os.path.getsize(existing_gen) > 0:
        have_vo = (not use_source_audio) or (os.path.exists(existing_vo) and os.path.getsize(existing_vo) > 0)
        if have_vo:
            # 本地文件是从 R2 sync 下来的，先确认 R2 上确实存在，存在就直接复用，不回传
            gen_in_r2 = exists_in_r2(shot_index, 'generated_shots')
            vo_in_r2 = (not use_source_audio) or exists_in_r2(shot_index, 'voice-over')
            if gen_in_r2 and vo_in_r2:
                print(f"Shot {shot_index}: Reusing existing generated video (already in R2, no re-upload), skipping regeneration")
                notify_subtask_python("update", shot_index, "COMPLETED", f"{task_id}/generated_shots/shot_{shot_index}.mp4")
                return (shot_index, True)

            # 本地有文件但 R2 缺（上一轮上传失败/被中断），补传后再复用
            print(f"Shot {shot_index}: Local copy exists but missing in R2 (gen={gen_in_r2}, voice-over={vo_in_r2}), re-uploading")
            if use_source_audio and not vo_in_r2:
                upload_to_r2(existing_vo, shot_index, 'voice-over')
            if gen_in_r2 or upload_to_r2(existing_gen, shot_index, 'generated_shots'):
                print(f"Shot {shot_index}: Reusing existing generated video (re-upload done), skipping regeneration")
                notify_subtask_python("update", shot_index, "COMPLETED", f"{task_id}/generated_shots/shot_{shot_index}.mp4")
                return (shot_index, True)

    def gen_and_save(prompt_text, subdir):
        generated_path = generate_video(token_index, [first_frame_url, last_frame_url], prompt_text, shot_index, duration, output_fps)
        if not generated_path:
            return False
        local = f'./{subdir}/shot_{shot_index}.mp4'
        os.makedirs(os.path.dirname(local), exist_ok=True)
        try:
            if os.path.abspath(generated_path) != os.path.abspath(local):
                shutil.copyfile(generated_path, local)
        except Exception as e:
            print(f"Error copying generated shot {shot_index} ({subdir}): {str(e)}")
            return False
        if not upload_to_r2(local, shot_index, subdir):
            print(f"Error: upload to R2 failed for shot {shot_index} ({subdir})")
            return False
        return True

    output_path = f"{task_id}/generated_shots/shot_{shot_index}.mp4"

    if use_source_audio:
        # 画外音镜头：两遍生成——pass1 带台词取音轨，pass2 台词置空取无口型画面
        print(f"Shot {shot_index}: 画外音镜头，两遍生成（pass1=音轨, pass2=无口型画面）")
        p1 = build_main_prompt(subtitles_all)
        print(f"=== Shot {shot_index} Pass1(voice) Prompt ==="); print(p1); print(f"=== End Pass1 ===")
        if not gen_and_save(p1, 'voice-over'):
            notify_subtask_python("update", shot_index, "FAILED", "", "pass1(voice) generation failed")
            return (shot_index, False)
        p2 = build_main_prompt("")
        print(f"=== Shot {shot_index} Pass2(video) Prompt ==="); print(p2); print(f"=== End Pass2 ===")
        if not gen_and_save(p2, 'generated_shots'):
            notify_subtask_python("update", shot_index, "FAILED", "", "pass2(video) generation failed")
            return (shot_index, False)
        print(f"Successfully generated shot {shot_index} (voice-over two-pass)")
        notify_subtask_python("update", shot_index, "COMPLETED", output_path)
        return (shot_index, True)
    else:
        main_prompt = build_main_prompt(subtitles_on)
        print(f"=== Shot {shot_index} Full Prompt ==="); print(main_prompt); print(f"=== End Shot {shot_index} Prompt ===")
        if not gen_and_save(main_prompt, 'generated_shots'):
            print(f"Error: Failed to generate shot {shot_index}")
            notify_subtask_python("update", shot_index, "FAILED", "", "Failed to generate video")
            return (shot_index, False)
        print(f"Successfully generated shot {shot_index}")
        notify_subtask_python("update", shot_index, "COMPLETED", output_path)
        return (shot_index, True)

effective_concurrency = int(os.environ.get('EFFECTIVE_CONCURRENCY', '2'))
token_count = len(hf_tokens)
max_workers = max(1, min(token_count, effective_concurrency))
print(f"Starting concurrent shot generation with {max_workers} workers (effective concurrency: {effective_concurrency}, HF tokens: {token_count}, space: {HF_SPACE_ID})...")

round_success = 0
round_failed = 0

with ThreadPoolExecutor(max_workers=max_workers) as executor:
    futures = {executor.submit(process_shot, idx): idx for idx in pending_indices}
    
    for future in as_completed(futures):
        shot_index, success = future.result()
        if success:
            round_success += 1
        else:
            round_failed += 1

missing = []
subtask_index_str = os.environ.get('SUBTASK_INDEX', '')
if subtask_index_str:
    check_indices = [int(subtask_index_str)]
else:
    check_indices = list(range(len(storyboards)))
for i in check_indices:
    filepath = f'./generated_shots/shot_{i}.mp4'
    if not (os.path.exists(filepath) and os.path.getsize(filepath) > 0):
        missing.append(str(i))

with open('/tmp/missing_indices.txt', 'w') as f:
    f.write(','.join(missing))

print(f"=== Round Complete ===")
print(f"Round success: {round_success}")
print(f"Round failed: {round_failed}")
print(f"Still missing: {','.join(missing) if missing else 'none'}")

PYTHON_SCRIPT

    echo "Uploading generated shots..."
    aws s3 sync "./generated_shots" "s3://$R2_BUCKET_NAME/${TASK_ID}/generated_shots" \
        --endpoint-url "$R2_ENDPOINT_URL"

    MISSING_INDICES=$(cat "$MISSING_FILE")

    COMPLETED=$((SHOT_COUNT - $(echo "$MISSING_INDICES" | tr -cd ',' | wc -c) - $([ -z "$MISSING_INDICES" ] && echo 0 || echo 1)))
    if [ -z "$MISSING_INDICES" ]; then
        COMPLETED=$SHOT_COUNT
        FAILED_COUNT=0
    else
        MISSING_COUNT=$(echo "$MISSING_INDICES" | tr ',' '\n' | grep -c .)
        COMPLETED=$((SHOT_COUNT - MISSING_COUNT))
        FAILED_COUNT=$MISSING_COUNT
    fi

    report_progress "$round" "$COMPLETED" "$FAILED_COUNT"

    if [ -z "$MISSING_INDICES" ]; then
        echo "=== All shots completed at round $round ==="
        break
    fi

    echo "Round $round: $FAILED_COUNT shots still missing, will retry..."
    echo "$MISSING_INDICES" > "$PENDING_FILE"

done

FINAL_MISSING=$(cat "$MISSING_FILE" 2>/dev/null || echo "")
if [ -n "$SUBTASK_INDEX" ]; then
    SUBTASK_FILE="./generated_shots/shot_${SUBTASK_INDEX}.mp4"
    if [ -f "$SUBTASK_FILE" ] && [ -s "$SUBTASK_FILE" ]; then
        echo "Shot generation subtask completed successfully. Shot ${SUBTASK_INDEX} generated."
    else
        echo "ERROR: Shot ${SUBTASK_INDEX} generation failed"
        exit 1
    fi
else
    if [ -n "$FINAL_MISSING" ]; then
        MISSING_COUNT=$(echo "$FINAL_MISSING" | tr ',' '\n' | grep -c .)
        echo "ERROR: $MISSING_COUNT shots failed after $MAX_ROUNDS rounds: [$FINAL_MISSING]"
        echo "Shots that could not be generated: $FINAL_MISSING"
        exit 1
    fi
    echo "Shot generation phase completed. All $SHOT_COUNT shots generated successfully."
fi
