# -*- coding: utf-8 -*-
"""
🍎 天河網絡 (Tianhe Network) macOS CI/CD 雲端打包與下載自動化管理器
功能：
1. 提取 GitHub Token 並安全通訊 (不輸出 Token)
2. 觸發 / 監聽 GitHub Actions: Build Tianhe macOS DMG
3. 即時輸出雲端構建日誌與步驟進度
4. 建構完成自動下載最新 DMG / ZIP 產物至 dist_mac/ 與 打包上傳/
5. 驗證產物完整性
"""

import argparse
import hashlib
import os
import sys
import time
import json
import re
import zipfile
import shutil
import urllib.request
import urllib.error
from pathlib import Path

WORKSPACE_MAC = Path(__file__).resolve().parent.parent
WORKSPACE_ROOT = WORKSPACE_MAC.parent
UPLOAD_DIR = WORKSPACE_ROOT / "打包上傳"
DIST_MAC = WORKSPACE_MAC / "dist_mac"
UPLOAD_DIR.mkdir(parents=True, exist_ok=True)
DIST_MAC.mkdir(parents=True, exist_ok=True)

def get_github_token():
    for env_name in ("GITHUB_TOKEN", "GH_TOKEN"):
        val = os.environ.get(env_name, "").strip()
        if val:
            return val

    import urllib.parse
    import subprocess
    cred_candidates = [
        Path.home() / ".git-credentials",
        Path("/home/agyrunner/.git-credentials"),
        Path("/root/.git-credentials"),
    ]
    for cred_path in cred_candidates:
        if cred_path.exists():
            try:
                for line in cred_path.read_text(encoding="utf-8", errors="ignore").splitlines():
                    line = line.strip()
                    if "github.com" in line and "://" in line and "@" in line:
                        pw = urllib.parse.urlparse(line).password
                        if pw:
                            return pw
            except Exception:
                pass

    try:
        res = subprocess.run(
            ["git", "credential", "fill"],
            input="protocol=https\nhost=github.com\n\n",
            capture_output=True,
            text=True,
            timeout=5,
        )
        if res.returncode == 0:
            for line in res.stdout.splitlines():
                if line.startswith("password="):
                    pw = line.split("=", 1)[1].strip()
                    if pw:
                        return pw
    except Exception:
        pass

    git_cfg = (WORKSPACE_MAC / ".git" / "config").read_text(encoding="utf-8")
    m = re.search(r"github_pat_[A-Za-z0-9_]+", git_cfg)
    if not m:
        m = re.search(r"ghp_[A-Za-z0-9_]+", git_cfg)
    if not m:
        raise ValueError("無法找到有效的 GitHub Token！")
    return m.group(0)

def api_request(url, token, method="GET", data=None):
    headers = {
        "Authorization": f"Bearer {token}",
        "Accept": "application/vnd.github+json",
        "User-Agent": "Tianhe-CI-Manager/3.6.0"
    }
    last_err = None
    for attempt in range(1, 4):
        try:
            req = urllib.request.Request(url, data=data, headers=headers, method=method)
            with urllib.request.urlopen(req, timeout=30) as resp:
                return resp.read(), resp.headers
        except (urllib.error.URLError, TimeoutError) as e:
            last_err = e
            if attempt < 3:
                wait_s = attempt * 3
                print(f"  ⚠️ API 請求逾時/失敗 (第 {attempt}/3 次)，{wait_s}s 後重試: {e}")
                time.sleep(wait_s)
    raise last_err


def compute_sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest().upper()

def get_latest_runs(token, limit=5):
    url = f"https://api.github.com/repos/passerby7890/MyClashClient/actions/runs?per_page={limit}"
    raw, _ = api_request(url, token)
    return json.loads(raw.decode("utf-8")).get("workflow_runs", [])

def get_run_jobs(run_id, token):
    url = f"https://api.github.com/repos/passerby7890/MyClashClient/actions/runs/{run_id}/jobs"
    raw, _ = api_request(url, token)
    return json.loads(raw.decode("utf-8")).get("jobs", [])

def get_run_artifacts(run_id, token):
    url = f"https://api.github.com/repos/passerby7890/MyClashClient/actions/runs/{run_id}/artifacts"
    raw, _ = api_request(url, token)
    return json.loads(raw.decode("utf-8")).get("artifacts", [])

def download_artifact_zip(artifact_id, dest_zip, token):
    url = f"https://api.github.com/repos/passerby7890/MyClashClient/actions/artifacts/{artifact_id}/zip"
    headers = {
        "Authorization": f"Bearer {token}",
        "Accept": "application/vnd.github+json",
        "User-Agent": "Tianhe-CI-Manager/3.6.0"
    }
    class NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, req, fp, code, msg, hdrs, newurl):
            return None

    opener = urllib.request.build_opener(NoRedirect)
    req = urllib.request.Request(url, headers=headers)
    redirect_url = None
    try:
        opener.open(req, timeout=30)
    except urllib.error.HTTPError as e:
        if e.code in (301, 302, 307, 308):
            redirect_url = e.headers.get("Location")
        else:
            raise

    dl_url = redirect_url if redirect_url else url
    dl_headers = {"User-Agent": "Tianhe-CI-Manager/3.6.0"}
    if not redirect_url:
        dl_headers["Authorization"] = f"Bearer {token}"

    print(f"  -> 下載中: {dest_zip.name} ...")
    req_dl = urllib.request.Request(dl_url, headers=dl_headers)
    with urllib.request.urlopen(req_dl, timeout=300) as resp:
        with open(dest_zip, "wb") as f:
            while True:
                chunk = resp.read(1024 * 512)
                if not chunk:
                    break
                f.write(chunk)
    print(f"  ✅ 下載完成: {dest_zip.name} ({dest_zip.stat().st_size:,} bytes)")

def run_git_push():
    import subprocess
    print(">>> 執行 git push origin main 觸發 GitHub Actions 雲端構建...")
    res = subprocess.run(
        ["git", "-C", str(WORKSPACE_MAC), "push", "origin", "main"],
        capture_output=True,
        text=True
    )
    if res.returncode != 0:
        print(f"Git push 失敗: {res.stderr}")
        return False
    print(f"  ✅ Git push 成功！\n{res.stdout.strip()}")
    return True

def monitor_and_download(head_commit=None, sync_upload=True):
    token = get_github_token()
    print(">>> 查詢 GitHub Actions 流水線狀態...")
    target_run = None
    for attempt in range(24):
        try:
            runs = get_latest_runs(token, limit=10)
            for r in runs:
                r_commit = r.get("head_commit", {}).get("id", "") or r.get("head_sha", "")
                if head_commit and r_commit.startswith(head_commit):
                    target_run = r
                    break
                elif not head_commit:
                    target_run = r
                    break
            if target_run:
                break
        except Exception as e:
            print(f"  ⚠️ 查詢流水線警告: {e}")
        print(f"  等候流水線觸發 (重試 {attempt+1}/24)...")
        time.sleep(5)

    if not target_run:
        print("❌ 未能找到對應的 GitHub Actions 流水線！")
        return False

    run_id = target_run["id"]
    run_url = target_run["html_url"]
    commit_id = target_run.get("head_commit", {}).get("id", "")[:7]
    print(f"  🎯 捕獲流水線: ID={run_id} | Commit={commit_id} | 連結: {run_url}")

    # 輪詢直至完成
    last_step_name = ""
    start_time = time.time()
    while True:
        try:
            url = f"https://api.github.com/repos/passerby7890/MyClashClient/actions/runs/{run_id}"
            raw, _ = api_request(url, token)
            run_data = json.loads(raw.decode("utf-8"))
            status = run_data["status"]
            conclusion = run_data.get("conclusion")

            # 抓取當前執行的步驟
            jobs = get_run_jobs(run_id, token)
            curr_job = jobs[0] if jobs else {}
            curr_step = ""
            for s in curr_job.get("steps", []):
                if s.get("status") == "in_progress":
                    curr_step = s.get("name")
                    break

            elapsed = int(time.time() - start_time)
            m, s = divmod(elapsed, 60)
            if curr_step and curr_step != last_step_name:
                last_step_name = curr_step
                print(f"  [{m:02d}:{s:02d}] ⚙️ 正在執行: {curr_step}")
            else:
                print(f"  [{m:02d}:{s:02d}] 狀態: {status} | 步驟: {last_step_name or '等待中'}")

            if status == "completed":
                print(f"\n🎉 流水線執行結束！最終結論: {conclusion}")
                if conclusion != "success":
                    print(f"❌ 流水線未成功結束: {conclusion}")
                    return False
                break

            time.sleep(15)
        except Exception as e:
            print(f"  ⚠️ 輪詢狀態警告: {e}")
            time.sleep(10)

    # 成功完成，開始獲取 Artifacts
    print("\n>>> 開始檢索並下載構建產物...")
    artifacts = get_run_artifacts(run_id, token)
    print(f"  找到 {len(artifacts)} 個產物:")
    for a in artifacts:
        print(f"  - {a['name']} (ID: {a['id']}, 大小: {a['size_in_bytes']:,} bytes)")

    dmg_artifact = next((a for a in artifacts if "macOS" in a["name"] or "dmg" in a["name"].lower()), None)
    if not dmg_artifact:
        dmg_artifact = artifacts[0] if artifacts else None

    if not dmg_artifact:
        print("❌ 未在產物列表中找到 DMG 建構包！")
        return False

    temp_zip = DIST_MAC / f"artifact_{dmg_artifact['id']}.zip"
    download_artifact_zip(dmg_artifact["id"], temp_zip, token)

    # 解壓縮並定位 .dmg 檔案
    extracted_dmg = None
    with zipfile.ZipFile(temp_zip, "r") as zf:
        zf.extractall(DIST_MAC)
        for name in zf.namelist():
            if name.endswith(".dmg"):
                extracted_dmg = DIST_MAC / name
                break

    if not extracted_dmg or not extracted_dmg.exists():
        dmg_list = list(DIST_MAC.glob("*.dmg"))
        if dmg_list:
            extracted_dmg = max(dmg_list, key=lambda p: p.stat().st_mtime)

    if not extracted_dmg:
        print("❌ 解壓後未發現 .dmg 檔案！")
        return False

    dmg_size = extracted_dmg.stat().st_size
    dmg_sha256 = compute_sha256(extracted_dmg)
    print(f"\n  💿 成功取得最新 macOS DMG 鏡像: {extracted_dmg.name} ({dmg_size:,} bytes)")
    print(f"  🔐 SHA-256: {dmg_sha256}")

    # 同步下載驗收證據產物 (mac-acceptance-evidence) 至 dist_mac/ci_evidence
    evidence_artifact = next((a for a in artifacts if "evidence" in a["name"].lower()), None)
    if evidence_artifact:
        ev_zip = DIST_MAC / f"evidence_{evidence_artifact['id']}.zip"
        ev_dir = DIST_MAC / "ci_evidence"
        try:
            download_artifact_zip(evidence_artifact["id"], ev_zip, token)
            if ev_dir.exists():
                shutil.rmtree(ev_dir, ignore_errors=True)
            ev_dir.mkdir(parents=True, exist_ok=True)
            with zipfile.ZipFile(ev_zip, "r") as ezf:
                ezf.extractall(ev_dir)
            print(f"  📄 已保存雲端驗收報告至: {ev_dir}")
        except Exception as e:
            print(f"  ⚠️ 下載驗收證據失敗 (略過): {e}")
        finally:
            try:
                ev_zip.unlink(missing_ok=True)
            except Exception:
                pass

    if sync_upload:
        # 同步複製到 打包上傳/ 目錄
        target_dmg = UPLOAD_DIR / "mac.dmg"
        target_zip = UPLOAD_DIR / "mac.zip"
        shutil.copy2(extracted_dmg, target_dmg)
        shutil.copy2(temp_zip, target_zip)

        print(f"  ✅ 已同步至發布目錄: {target_dmg} ({target_dmg.stat().st_size:,} bytes)")
        print(f"  ✅ 已同步至發布目錄: {target_zip} ({target_zip.stat().st_size:,} bytes)")
        output_path = target_dmg
    else:
        print(f"  ⏭️ --no-upload-sync 已啟用，保留產物於: {extracted_dmg}（未同步至 打包上傳/）")
        output_path = extracted_dmg

    # 乾淨清理暫存
    try:
        temp_zip.unlink()
    except Exception:
        pass

    print("\n" + "=" * 80)
    print("🍎 macOS 雲端打包、自動驗收與產物驗證全流程圓滿成功！")
    print(f"   Run ID:   {run_id} ({run_url})")
    print(f"   產物路徑: {output_path}")
    print(f"   產物大小: {dmg_size:,} bytes ({round(dmg_size / 1024 / 1024, 2)} MB)")
    print(f"   SHA-256:  {dmg_sha256}")
    print("=" * 80)
    return True

if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Tianhe macOS CI Manager")
    parser.add_argument("--download-only", action="store_true", help="Do not git push; track/download existing run")
    parser.add_argument("--no-upload-sync", action="store_true", help="Do not copy DMG/ZIP into 打包上傳/")
    parser.add_argument("--commit", type=str, default=None, help="Match CI run for specific commit hash prefix")
    args = parser.parse_args()

    sync_upload = not args.no_upload_sync
    ok = False
    if args.download_only:
        ok = monitor_and_download(head_commit=args.commit, sync_upload=sync_upload)
    else:
        if run_git_push():
            import subprocess
            head = args.commit or subprocess.check_output(
                ["git", "-C", str(WORKSPACE_MAC), "rev-parse", "HEAD"],
                text=True
            ).strip()[:7]
            ok = monitor_and_download(head_commit=head, sync_upload=sync_upload)
    sys.exit(0 if ok else 1)

