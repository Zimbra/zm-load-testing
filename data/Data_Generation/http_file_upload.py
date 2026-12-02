#!/usr/bin/env python3
# test_http_uploads.py
# Usage example across 5,000 users:
#   python3 test_http_uploads.py \
#     --url https://mail.example.com/service/upload \
#     --zimbra-host mail.example.com \
#     --user-prefix user --domain mail.example.com \
#     --password "YourActualPassword" \
#     --total-users 5000 \
#     --user-selection round-robin \
#     --duration 300 \
#     --concurrency 10 \
#     --commit-to-briefcase

import argparse
import asyncio
import os
import random
import re
import ssl
import time
import aiohttp
import numpy as np


# ==============================================================================
# Syntactically Valid Binary & Text File Generators
# ==============================================================================

def build_valid_pdf(target_bytes: int) -> bytes:
    header = b"%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Count 1/Kids[3 0 R]>>endobj\n3 0 obj<</Type/Page/MediaBox[0 0 612 792]/Parent 2 0 R/Resources<<>>>>endobj\n"
    trailer = b"\nxref\n0 4\n0000000000 65535 f \n0000000010 00000 n \n0000000060 00000 n \n0000000111 00000 n \ntrailer<</Size 4/Root 1 0 R>>\nstartxref\n190\n%%EOF\n"
    fixed_len = len(header) + len(trailer)
    if target_bytes <= fixed_len:
        return header + trailer
    pad_len = target_bytes - fixed_len
    padding = b"% " + (b"A" * (pad_len - 3)) + b"\n"
    return header + padding + trailer


def build_valid_jpeg(target_bytes: int) -> bytes:
    header = bytes.fromhex("FFD8FFE000104A46494600010101006000600000FFDB004300") + (b"\x08" * 64)
    trailer = bytes.fromhex("FFD9")
    fixed_len = len(header) + len(trailer)
    if target_bytes <= fixed_len:
        return header + trailer
    pad_needed = target_bytes - fixed_len
    com_header = bytes.fromhex("FFFE")
    seg_data_len = min(pad_needed - 2, 65533)
    if seg_data_len > 0:
        com_len_bytes = (seg_data_len + 2).to_bytes(2, byteorder="big")
        comment_chunk = com_header + com_len_bytes + (b"J" * seg_data_len)
        remaining = pad_needed - len(comment_chunk)
        return header + comment_chunk + (b"\x00" * remaining) + trailer
    return header + (b"\x00" * pad_needed) + trailer


def build_valid_png(target_bytes: int) -> bytes:
    sig_ihdr = bytes.fromhex("89504E470D0A1A0A0000000D4948445200000001000000010802000000907753DE")
    iend = bytes.fromhex("0000000049454E44AE426082")
    fixed_len = len(sig_ihdr) + len(iend)
    if target_bytes <= fixed_len:
        return sig_ihdr + iend
    pad_needed = target_bytes - fixed_len
    chunk_len = max(0, pad_needed - 12)
    chunk_type = b"prVf"
    chunk_data = b"P" * chunk_len
    custom_chunk = chunk_len.to_bytes(4, "big") + chunk_type + chunk_data + b"\x00\x00\x00\x00"
    return sig_ihdr + custom_chunk + iend


def build_valid_mpg(target_bytes: int) -> bytes:
    header = bytes.fromhex("000001BA4400040004010189C3F8000001BB000680C0C08080C0")
    trailer = bytes.fromhex("000001B9")
    fixed_len = len(header) + len(trailer)
    if target_bytes <= fixed_len:
        return header + trailer
    pad_len = target_bytes - fixed_len
    return header + (b"\xFF" * pad_len) + trailer


def build_valid_csv(target_bytes: int) -> bytes:
    lines = ["id,timestamp,user,operation,status,payload_size,notes\n"]
    row_idx = 1
    current_bytes = len(lines[0].encode("utf-8"))
    while current_bytes < target_bytes:
        row = f"{row_idx},{int(time.time())},perf_user@perf.local,UPLOAD,SUCCESS,{target_bytes},Performance benchmark validation row\n"
        row_b = row.encode("utf-8")
        if current_bytes + len(row_b) > target_bytes:
            diff = target_bytes - current_bytes
            if diff > 1:
                row = "#" + ("X" * (diff - 2)) + "\n"
                lines.append(row)
            break
        lines.append(row)
        current_bytes += len(row_b)
        row_idx += 1
    return "".join(lines).encode("utf-8")


FILE_FACTORIES = {
    "pdf": (build_valid_pdf, "application/pdf", "pdf"),
    "jpg": (build_valid_jpeg, "image/jpeg", "jpg"),
    "png": (build_valid_png, "image/png", "png"),
    "mpg": (build_valid_mpg, "video/mpeg", "mpg"),
    "csv": (build_valid_csv, "text/csv", "csv"),
}


def get_file_payload(file_ext: str, size_bytes: int) -> tuple[bytes, str, str]:
    ext = file_ext.lower().strip(".")
    if ext not in FILE_FACTORIES:
        ext = "pdf"
    factory, mime, ext = FILE_FACTORIES[ext]
    return factory(size_bytes), mime, ext


# ==============================================================================
# Token Manager (On-Demand Caching for up to 5k+ users)
# ==============================================================================

class ZimbraTokenManager:
    def __init__(self, host: str, domain: str, prefix: str, password: str, static_token: str = None):
        self.host = host
        self.domain = domain
        self.prefix = prefix
        self.password = password
        self.static_token = static_token
        self._cache = {}
        self._lock = asyncio.Lock()

    async def get_token(self, session: aiohttp.ClientSession, user_index: int) -> str:
        if self.static_token:
            return self.static_token

        username = f"{self.prefix}{user_index}@{self.domain}"

        # Fast path
        if username in self._cache:
            return self._cache[username]

        async with self._lock:
            # Recheck inside lock
            if username in self._cache:
                return self._cache[username]

            soap_url = f"https://{self.host}/service/soap"
            body = f"""<soap:Envelope xmlns:soap="http://www.w3.org/2003/05/soap-envelope">
              <soap:Header><context xmlns="urn:zimbra"/></soap:Header>
              <soap:Body>
                <AuthRequest xmlns="urn:zimbraAccount">
                  <account by="name">{username}</account>
                  <password>{self.password}</password>
                </AuthRequest>
              </soap:Body>
            </soap:Envelope>"""

            headers = {"Content-Type": "application/soap+xml; charset=utf-8"}
            try:
                async with session.post(soap_url, data=body, headers=headers, timeout=10) as resp:
                    text = await resp.text()
                    match = re.search(r"<authToken>(.*?)</authToken>", text)
                    if match:
                        token = match.group(1)
                        self._cache[username] = token
                        return token
                    return ""
            except Exception as e:
                return ""


# ==============================================================================
# Upload & Commit Logic
# ==============================================================================

def extract_upload_id(response_text: str) -> str:
    if not response_text:
        return ""
    match = re.search(r'([0-9a-fA-F-]{36}:[0-9a-fA-F-]{36})', response_text)
    if match:
        return match.group(1)
    match = re.search(r'id["\']?\s*:\s*["\']?([0-9a-fA-F-]{36})', response_text)
    return match.group(1) if match else ""


async def commit_to_briefcase(session: aiohttp.ClientSession, zimbra_host: str, auth_token: str, upload_id: str) -> tuple[bool, float, str]:
    start_t = time.time()
    soap_url = f"https://{zimbra_host}/service/soap"
    body = f"""<soap:Envelope xmlns:soap="http://www.w3.org/2003/05/soap-envelope">
      <soap:Header>
        <context xmlns="urn:zimbra">
          <authToken>{auth_token}</authToken>
        </context>
      </soap:Header>
      <soap:Body>
        <SaveDocumentRequest xmlns="urn:zimbraMail">
          <doc l="16">
            <upload id="{upload_id}"/>
          </doc>
        </SaveDocumentRequest>
      </soap:Body>
    </soap:Envelope>"""

    headers = {
        "Content-Type": "application/soap+xml; charset=utf-8",
        "Cookie": f"ZM_AUTH_TOKEN={auth_token}",
    }

    try:
        async with session.post(soap_url, data=body, headers=headers, timeout=30) as resp:
            text = await resp.text()
            commit_latency = time.time() - start_t
            if resp.status == 200 and "SaveDocumentResponse" in text:
                return True, commit_latency, ""
            return False, commit_latency, text[:150]
    except Exception as e:
        return False, time.time() - start_t, str(e)


async def upload_worker(
    session: aiohttp.ClientSession,
    url: str,
    payload: bytes,
    content_type: str,
    file_ext: str,
    category: str,
    user_idx: int,
    auth_token: str = None,
    zimbra_host: str = None,
    do_commit: bool = False,
) -> dict:
    start_t = time.time()
    cookies = {"ZM_AUTH_TOKEN": auth_token} if auth_token else {}
    filename = f"u{user_idx}_{category}_{int(start_t * 1000)}.{file_ext}"

    try:
        data = aiohttp.FormData()
        data.add_field("file", payload, filename=filename, content_type=content_type)

        async with session.post(url, data=data, cookies=cookies, timeout=60) as resp:
            body = await resp.text()
            upload_latency = time.time() - start_t

            error_snippet = None
            if resp.status not in (200, 201, 204):
                error_snippet = body[:200].strip()

            commit_ok = None
            commit_latency = 0.0

            if do_commit and resp.status in (200, 201, 204) and auth_token and zimbra_host:
                upload_id = extract_upload_id(body)
                if upload_id:
                    commit_ok, commit_latency, commit_err = await commit_to_briefcase(
                        session, zimbra_host, auth_token, upload_id
                    )
                    if not commit_ok:
                        error_snippet = f"Commit failed: {commit_err}"
                else:
                    commit_ok = False
                    error_snippet = f"Could not parse uploadId: {body[:100]}"

            return {
                "category": category,
                "file_type": file_ext,
                "user_idx": user_idx,
                "status": resp.status,
                "latency": upload_latency,
                "commit_latency": commit_latency,
                "commit_ok": commit_ok,
                "bytes": len(payload) if resp.status in (200, 201, 204) else 0,
                "error": error_snippet,
            }
    except Exception as e:
        return {
            "category": category,
            "file_type": file_ext,
            "user_idx": user_idx,
            "status": None,
            "latency": time.time() - start_t,
            "commit_latency": 0.0,
            "commit_ok": False if do_commit else None,
            "bytes": 0,
            "error": str(e),
        }


# ==============================================================================
# Reporting & Main
# ==============================================================================

def print_stats(title: str, results: list, total_duration: float, check_commits: bool = False):
    successes = [r for r in results if r["status"] in (200, 201, 204)]
    failures = [r for r in results if r not in successes]
    latencies_ms = [r["latency"] * 1000 for r in successes]
    total_bytes = sum(r["bytes"] for r in successes)
    throughput_mb_s = (total_bytes / (1024 * 1024)) / total_duration if total_duration > 0 else 0
    reqs_per_sec = len(results) / total_duration if total_duration > 0 else 0

    unique_users = len(set(r["user_idx"] for r in successes))

    print(f"\n--- {title} ---")
    print(f"Total Requests      : {len(results)} (across {unique_users} distinct accounts)")
    print(f"Successful Uploads  : {len(successes)} ({(len(successes)/len(results)*100) if results else 0:.1f}%)")
    print(f"Failed Uploads      : {len(failures)}")
    print(f"Throughput          : {reqs_per_sec:.2f} req/s | {throughput_mb_s:.2f} MB/s")

    if latencies_ms:
        print(f"Upload Latency p50  : {np.percentile(latencies_ms, 50):.2f} ms")
        print(f"Upload Latency p90  : {np.percentile(latencies_ms, 90):.2f} ms")
        print(f"Upload Latency p95  : {np.percentile(latencies_ms, 95):.2f} ms")
        print(f"Upload Latency p99  : {np.percentile(latencies_ms, 99):.2f} ms")

    if check_commits:
        commits = [r for r in results if r.get("commit_ok") is not None]
        committed_ok = [r for r in commits if r.get("commit_ok") is True]
        commit_lats_ms = [r["commit_latency"] * 1000 for r in committed_ok if r["commit_latency"] > 0]
        if commits:
            print(f"Briefcase Commits   : {len(committed_ok)}/{len(commits)} ok")
            if commit_lats_ms:
                print(f"Commit Latency p50  : {np.percentile(commit_lats_ms, 50):.2f} ms")
                print(f"Commit Latency p95  : {np.percentile(commit_lats_ms, 95):.2f} ms")

    if failures:
        status_codes = {}
        for f in failures:
            k = f["status"] if f["status"] else "ConnectionError"
            status_codes[k] = status_codes.get(k, 0) + 1
        print(f"Failures Breakdown  : {status_codes}")


async def main():
    parser = argparse.ArgumentParser(description="Zimbra Distributed 5k User Pool Benchmark")
    parser.add_argument("--url", default="https://127.0.0.1/service/upload", help="Target upload URL")
    parser.add_argument("--concurrency", type=int, default=2, help="Number of concurrent upload workers")
    parser.add_argument("--duration", type=int, default=60, help="Test run duration in seconds")
    parser.add_argument("--pacing-delay", type=float, default=2.5, help="Sleep between batches in seconds")
    parser.add_argument("--commit-to-briefcase", action="store_true", help="Commit to Briefcase folder 16")

    # User Pool Distribution Controls
    parser.add_argument("--total-users", type=int, default=5000, help="Total pool size of users (e.g. 5000 for user1..user5000)")
    parser.add_argument("--user-start-idx", type=int, default=1, help="Starting user index (default: 1)")
    parser.add_argument(
        "--user-selection",
        choices=["round-robin", "random"],
        default="round-robin",
        help="Strategy to pick accounts from the user pool across iterations (default: round-robin)",
    )

    # File Types and Payloads
    parser.add_argument("--file-types", default="pdf,jpg,png,mpg,csv", help="Comma-separated file types")
    parser.add_argument("--small-size-kb", type=int, default=16, help="Small upload size in KB")
    parser.add_argument("--large-size-mb", type=int, default=5, help="Large upload size in MB")
    parser.add_argument("--weight-small", type=int, default=70, help="Weight for small uploads")
    parser.add_argument("--weight-large", type=int, default=30, help="Weight for large uploads")

    # Credentials
    parser.add_argument("--zimbra-host", default=None, help="Zimbra host/FQDN for SOAP auth & commit")
    parser.add_argument("--user-prefix", default="user", help="Zimbra username prefix (e.g., user)")
    parser.add_argument("--domain", default="zimbraeng.com", help="Zimbra email domain")
    parser.add_argument("--password", default=None, help="Password for Zimbra users")
    parser.add_argument("--auth-token", default=None, help="Static pre-generated ZM_AUTH_TOKEN (optional)")

    args = parser.parse_args()

    allowed_types = [t.strip().lower() for t in args.file_types.split(",") if t.strip().lower() in FILE_FACTORIES]
    if not allowed_types:
        allowed_types = ["pdf", "jpg", "png", "mpg", "csv"]

    print(f"Pre-generating file payload templates ({allowed_types})...")
    payload_cache = {}
    for ft in allowed_types:
        payload_cache[(ft, "small")] = get_file_payload(ft, args.small_size_kb * 1024)
        payload_cache[(ft, "large")] = get_file_payload(ft, args.large_size_mb * 1024 * 1024)

    token_mgr = ZimbraTokenManager(
        host=args.zimbra_host,
        domain=args.domain,
        prefix=args.user_prefix,
        password=args.password,
        static_token=args.auth_token,
    )

    ssl_ctx = ssl.create_default_context()
    ssl_ctx.check_hostname = False
    ssl_ctx.verify_mode = ssl.CERT_NONE

    connector = aiohttp.TCPConnector(limit=args.concurrency * 2, ssl=ssl_ctx)

    async with aiohttp.ClientSession(connector=connector) as session:
        print(f"\n=======================================================")
        print(f"Target URL            : {args.url}")
        print(f"Concurrency           : {args.concurrency} concurrent workers")
        print(f"Duration              : {args.duration} seconds (Pacing: {args.pacing_delay}s)")
        print(f"User Pool             : {args.total_users} accounts ({args.user_prefix}{args.user_start_idx}..{args.user_prefix}{args.user_start_idx + args.total_users - 1}@{args.domain})")
        print(f"User Selection        : {args.user_selection}")
        print(f"Permanent Commit      : {args.commit_to_briefcase}")
        print(f"Distribution Mix      : Small ({args.small_size_kb}KB): {args.weight_small}% | Large ({args.large_size_mb}MB): {args.weight_large}%")
        print(f"=======================================================\n")

        all_results = []
        start_time = time.time()
        end_time = start_time + args.duration
        iteration = 0
        current_user_offset = 0

        categories = ["small", "large"]
        weights = [args.weight_small, args.weight_large]

        while time.time() < end_time:
            iteration += 1

            # Select user accounts for this batch from the 5,000-user pool
            batch_users = []
            if args.user_selection == "round-robin":
                for _ in range(args.concurrency):
                    user_num = args.user_start_idx + (current_user_offset % args.total_users)
                    batch_users.append(user_num)
                    current_user_offset += 1
            else:  # random
                batch_users = [
                    random.randint(args.user_start_idx, args.user_start_idx + args.total_users - 1)
                    for _ in range(args.concurrency)
                ]

            # Fetch tokens on demand (cached after first use)
            token_tasks = [token_mgr.get_token(session, u_idx) for u_idx in batch_users]
            batch_tokens = await asyncio.gather(*token_tasks)

            # Build batch tasks
            selected_categories = random.choices(categories, weights=weights, k=args.concurrency)
            tasks = []
            for i, cat in enumerate(selected_categories):
                u_idx = batch_users[i]
                token = batch_tokens[i]
                chosen_type = random.choice(allowed_types)
                payload_data, mime_type, ext = payload_cache[(chosen_type, cat)]

                tasks.append(
                    upload_worker(
                        session=session,
                        url=args.url,
                        payload=payload_data,
                        content_type=mime_type,
                        file_ext=ext,
                        category=cat,
                        user_idx=u_idx,
                        auth_token=token,
                        zimbra_host=args.zimbra_host,
                        do_commit=args.commit_to_briefcase,
                    )
                )

            batch_results = await asyncio.gather(*tasks)
            all_results.extend(batch_results)

            elapsed = time.time() - start_time
            completed = len(all_results)
            success = sum(1 for r in batch_results if r["status"] in (200, 201, 204))
            commit_cnt = sum(1 for r in batch_results if r.get("commit_ok") is True)
            commit_str = f" | {commit_cnt} committed" if args.commit_to_briefcase else ""
            users_str = f"users [{batch_users[0]}..{batch_users[-1]}]" if args.concurrency > 1 else f"user {batch_users[0]}"
            print(
                f"[{elapsed:6.1f}s / {args.duration}s] Iter {iteration:4d}: "
                f"Batch {len(batch_results)} ({success} ok{commit_str}) -> {users_str} | Total: {completed}"
            )

            if args.pacing_delay > 0:
                await asyncio.sleep(args.pacing_delay)

        total_duration = time.time() - start_time

    # Overall and subcategory summaries
    print("\n================== OVERALL SUMMARY RESULTS ==================")
    print_stats("ALL UPLOADS (COMBINED)", all_results, total_duration, check_commits=args.commit_to_briefcase)

    small_subset = [r for r in all_results if r["category"] == "small"]
    large_subset = [r for r in all_results if r["category"] == "large"]
    print_stats(f"SMALL UPLOADS ({args.small_size_kb} KB)", small_subset, total_duration, check_commits=args.commit_to_briefcase)
    print_stats(f"LARGE UPLOADS ({args.large_size_mb} MB)", large_subset, total_duration, check_commits=args.commit_to_briefcase)
    print("=============================================================")


if __name__ == "__main__":
    asyncio.run(main())
