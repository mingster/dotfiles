#!/usr/bin/env python3
"""GitHub REST API client with atomic ETag conditional-GET caching (#3294).

Moves read paths off GraphQL onto GitHub REST where HTTP 304 Not Modified responses
do not count against the hourly rate limit. Uses Python stdlib only.
"""
from __future__ import annotations

import argparse
import hashlib
import http.client
import json
import os
import re
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any, Callable, Iterable

DEFAULT_API_BASE = "https://api.github.com"
DEFAULT_CACHE_DIR = "~/.cache/agent-team/gh-rest"
DEFAULT_TIMEOUT = 30.0
API_VERSION = "2022-11-28"
USER_AGENT = "dotfiles-gh-rest/1"

_REPO_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
_LINK_PART_RE = re.compile(r"<([^>]+)>\s*;\s*([^,]+)")
_REL_NEXT_RE = re.compile(r'(?:^|;\s*)rel\s*=\s*"?next"?(?:\s*;|$)', re.I)
_TOKEN_PATTERNS = (
    re.compile(r"\bBearer\s+\S+", re.I),
    re.compile(r"\b(?:gh[pousr]_[A-Za-z0-9_]+|github_pat_[A-Za-z0-9_]+)"),
)

_UNSET = object()
_cached_gh_cli_token: Any = _UNSET


class GhRestError(RuntimeError):
    """Raised on GitHub REST HTTP, transport, response-format, or auth errors."""

    def __init__(self, message: str, status: int | None = None) -> None:
        super().__init__(message)
        self.status = status


def redact(text: str, secrets: Iterable[str] = ()) -> str:
    """Scrub exact secret values and GitHub token patterns from text."""
    out = str(text)
    for secret in secrets:
        if secret:
            out = out.replace(secret, "[REDACTED]")
    for pattern in _TOKEN_PATTERNS:
        out = pattern.sub("[REDACTED]", out)
    return out


def reset_token_cache() -> None:
    """Clear the process-level `gh auth token` cache (primarily for tests)."""
    global _cached_gh_cli_token
    _cached_gh_cli_token = _UNSET


def resolve_token(explicit_token: str | None = None) -> str:
    """Resolve GitHub bearer token from explicit arg, env, or `gh auth token` once per process."""
    global _cached_gh_cli_token
    if explicit_token is not None:
        tok = explicit_token.strip()
        if not tok:
            raise GhRestError("empty GitHub token")
        return tok
    for env_key in ("GH_TOKEN", "GITHUB_TOKEN"):
        val = os.environ.get(env_key, "").strip()
        if val:
            return val
    if _cached_gh_cli_token is _UNSET:
        try:
            proc = subprocess.run(
                ["gh", "auth", "token"],
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            _cached_gh_cli_token = None
            raise GhRestError(f"cannot resolve GitHub token via gh auth token: {redact(str(exc))}") from exc
        tok = proc.stdout.strip()
        if proc.returncode != 0 or not tok:
            _cached_gh_cli_token = None
            raise GhRestError("cannot resolve GitHub token from GH_TOKEN, GITHUB_TOKEN, or gh auth token")
        _cached_gh_cli_token = tok
    if not _cached_gh_cli_token:
        raise GhRestError("cannot resolve GitHub token from GH_TOKEN, GITHUB_TOKEN, or gh auth token")
    return str(_cached_gh_cli_token)


def default_cache_dir() -> Path:
    raw = os.environ.get("GH_REST_CACHE_DIR", "").strip() or DEFAULT_CACHE_DIR
    return Path(os.path.expanduser(raw))


def default_api_base() -> str:
    raw = os.environ.get("GH_REST_API_BASE", "").strip() or DEFAULT_API_BASE
    return raw.rstrip("/")


def default_timeout() -> float:
    raw = os.environ.get("GH_REST_TIMEOUT", "").strip()
    if not raw:
        return DEFAULT_TIMEOUT
    try:
        val = float(raw)
    except ValueError as exc:
        raise GhRestError(f"invalid GH_REST_TIMEOUT: {raw!r}") from exc
    if val <= 0:
        raise GhRestError(f"GH_REST_TIMEOUT must be > 0, got {val}")
    return val


def validate_repo(repo: str) -> tuple[str, str]:
    """Validate and split `owner/name`, rejecting path traversal or malformed slugs."""
    if not isinstance(repo, str) or not _REPO_RE.match(repo):
        raise ValueError(f"invalid repo slug (expected owner/name): {repo!r}")
    owner, name = repo.split("/", 1)
    if owner in (".", "..") or name in (".", ".."):
        raise ValueError(f"invalid repo slug (expected owner/name): {repo!r}")
    return owner, name


def validate_positive_int(name: str, value: int) -> int:
    if isinstance(value, bool) or not isinstance(value, int) or value < 1:
        raise ValueError(f"{name} must be a positive integer, got {value!r}")
    return value


def parse_next_link(link_header: str | None) -> str | None:
    """Extract the `rel="next"` URL from a GitHub REST Link header, or None."""
    if not link_header:
        return None
    for match in _LINK_PART_RE.finditer(link_header):
        url, params = match.group(1).strip(), match.group(2)
        if _REL_NEXT_RE.search(params):
            return url
    return None


def cache_key_for_url(url: str) -> str:
    return hashlib.sha256(url.encode("utf-8")).hexdigest()


def _same_origin(url: str, api_base: str) -> bool:
    u = urllib.parse.urlsplit(url)
    b = urllib.parse.urlsplit(api_base)
    return bool(u.scheme and u.netloc) and u.scheme.lower() == b.scheme.lower() and u.netloc.lower() == b.netloc.lower()


class _SameOriginRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Allow HTTP redirects only within the configured API origin so Bearer tokens never leak."""

    def __init__(self, api_base: str) -> None:
        super().__init__()
        self._api_base = api_base

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        resolved = urllib.parse.urljoin(req.full_url, newurl)
        if not _same_origin(resolved, self._api_base):
            raise GhRestError(f"refused cross-origin redirect: {redact(resolved)}")
        return super().redirect_request(req, fp, code, msg, headers, resolved)


def _read_cache(path: Path) -> dict[str, Any] | None:
    try:
        raw = path.read_text(encoding="utf-8")
        data = json.loads(raw)
    except (OSError, ValueError):
        return None
    if not isinstance(data, dict):
        return None
    etag = data.get("etag")
    if not isinstance(etag, str) or not etag.strip() or "body" not in data:
        return None
    return data


def _write_cache_atomic(cache_dir: Path, key: str, entry: dict[str, Any]) -> None:
    cache_dir.mkdir(parents=True, exist_ok=True)
    target = cache_dir / f"{key}.json"
    fd, tmp_name = tempfile.mkstemp(prefix=f".{key}.", suffix=".tmp", dir=str(cache_dir))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(entry, handle, separators=(",", ":"))
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp_name, target)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def _remove_cache(path: Path) -> None:
    try:
        path.unlink()
    except OSError:
        pass


def _extract_error_detail(body_bytes: bytes) -> str:
    snippet = body_bytes[:512].decode("utf-8", errors="replace").strip()
    if not snippet:
        return ""
    try:
        parsed = json.loads(snippet)
    except ValueError:
        return snippet
    if isinstance(parsed, dict) and isinstance(parsed.get("message"), str):
        return parsed["message"]
    return snippet


class GitHubRestClient:
    """Conditional-GET GitHub REST client backed by an atomic on-disk ETag cache."""

    def __init__(
        self,
        *,
        api_base: str | None = None,
        cache_dir: str | os.PathLike[str] | None = None,
        token: str | None = None,
        timeout: float | None = None,
    ) -> None:
        self.api_base = (api_base if api_base is not None else default_api_base()).rstrip("/")
        parsed_base = urllib.parse.urlsplit(self.api_base)
        if parsed_base.scheme.lower() not in ("http", "https") or not parsed_base.netloc:
            raise ValueError(f"invalid api_base URL: {redact(self.api_base)}")
        self.cache_dir = Path(os.path.expanduser(str(cache_dir))) if cache_dir is not None else default_cache_dir()
        self._explicit_token = token
        self.timeout = float(timeout) if timeout is not None else default_timeout()
        if self.timeout <= 0:
            raise ValueError(f"timeout must be > 0, got {self.timeout}")

    def _build_url(self, path: str, params: list[tuple[str, str]] | None = None) -> str:
        rel = path if path.startswith("/") else f"/{path}"
        url = f"{self.api_base}{rel}"
        if params:
            url = f"{url}?{urllib.parse.urlencode(params)}"
        return url

    def request_page(self, url: str) -> tuple[Any, str | None, bool]:
        """GET one URL using ETag caching. Returns (decoded_json, next_url, from_cache)."""
        if not _same_origin(url, self.api_base):
            raise GhRestError(f"refused cross-origin request URL: {redact(url)}")

        token = resolve_token(self._explicit_token)
        secrets = (token,)
        key = cache_key_for_url(url)
        cache_path = self.cache_dir / f"{key}.json"
        cached = _read_cache(cache_path)

        headers = {
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": API_VERSION,
            "Authorization": f"Bearer {token}",
            "User-Agent": USER_AGENT,
        }
        if cached is not None:
            headers["If-None-Match"] = cached["etag"]

        req = urllib.request.Request(url, headers=headers, method="GET")
        opener = urllib.request.build_opener(_SameOriginRedirectHandler(self.api_base))
        try:
            with opener.open(req, timeout=self.timeout) as resp:
                status = getattr(resp, "status", resp.getcode())
                raw = resp.read()
                etag = (resp.headers.get("ETag") or "").strip()
                link = resp.headers.get("Link")
        except urllib.error.HTTPError as exc:
            try:
                if exc.code == 304:
                    if cached is None:
                        raise GhRestError(
                            f"HTTP 304 without cached entry for {redact(url, secrets)}",
                            status=304,
                        ) from exc
                    resp_link = exc.headers.get("Link") if exc.headers else None
                    raw_next = parse_next_link(resp_link) if resp_link else cached.get("next_url")
                    next_url = urllib.parse.urljoin(url, raw_next) if raw_next else None
                    return cached["body"], next_url, True
                err_body = b""
                try:
                    err_body = exc.read()
                except (OSError, http.client.HTTPException):
                    pass
                detail = _extract_error_detail(err_body)
                msg = f"HTTP {exc.code} for {redact(url, secrets)}"
                if detail:
                    msg = f"{msg}: {redact(detail, secrets)}"
                raise GhRestError(msg, status=exc.code) from exc
            finally:
                try:
                    exc.close()
                except OSError:
                    pass
        except (urllib.error.URLError, http.client.HTTPException, TimeoutError, OSError) as exc:
            reason = getattr(exc, "reason", exc)
            detail = " ".join(redact(str(reason), secrets).splitlines()) or type(exc).__name__
            raise GhRestError(
                f"network error for {redact(url, secrets)}: {detail}"
            ) from exc

        if status != 200:
            raise GhRestError(f"unexpected HTTP {status} for {redact(url, secrets)}", status=status)

        try:
            body = json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, ValueError) as exc:
            raise GhRestError(f"invalid JSON response for {redact(url, secrets)}") from exc

        raw_next = parse_next_link(link)
        next_url = urllib.parse.urljoin(url, raw_next) if raw_next else None
        if etag:
            entry: dict[str, Any] = {"etag": etag, "body": body}
            if next_url:
                entry["next_url"] = next_url
            try:
                _write_cache_atomic(self.cache_dir, key, entry)
            except OSError as exc:
                detail = " ".join(redact(str(exc), secrets).splitlines()) or type(exc).__name__
                print(f"gh-rest: warning: cache write failed: {detail}", file=sys.stderr)
        elif cached is not None:
            _remove_cache(cache_path)

        return body, next_url, False

    def get_json(self, path: str, params: list[tuple[str, str]] | None = None) -> Any:
        url = self._build_url(path, params)
        body, _, _ = self.request_page(url)
        return body

    def get_paginated(
        self,
        path: str,
        params: list[tuple[str, str]] | None = None,
        *,
        limit: int | None = None,
        max_pages: int | None = None,
        extract_items: Callable[[Any], list[Any]] | None = None,
        item_filter: Callable[[Any], bool] | None = None,
    ) -> list[Any]:
        if limit is not None:
            if isinstance(limit, bool) or not isinstance(limit, int) or limit < 0:
                raise ValueError(f"limit must be >= 0, got {limit!r}")
            if limit == 0:
                return []
        if max_pages is not None:
            validate_positive_int("max_pages", max_pages)

        url: str | None = self._build_url(path, params)
        results: list[Any] = []
        pages = 0
        seen: set[str] = set()

        while url is not None:
            if max_pages is not None and pages >= max_pages:
                break
            if url in seen:
                break
            seen.add(url)

            data, next_url, _ = self.request_page(url)
            if extract_items is not None:
                items = extract_items(data)
            else:
                if not isinstance(data, list):
                    raise GhRestError(f"expected JSON array for {redact(url)}")
                items = data

            for item in items:
                if item_filter is None or item_filter(item):
                    results.append(item)
                    if limit is not None and len(results) >= limit:
                        return results

            pages += 1
            url = next_url

        return results

    def list_issues(
        self,
        repo: str,
        *,
        state: str = "open",
        labels: Iterable[str] | None = None,
        limit: int | None = None,
        max_pages: int | None = None,
    ) -> list[dict[str, Any]]:
        owner, name = validate_repo(repo)
        if state not in ("open", "closed", "all"):
            raise ValueError(f"invalid state: {state!r}")
        params: list[tuple[str, str]] = [("state", state), ("per_page", "100")]
        if labels:
            joined = ",".join(lbl.strip() for lbl in labels if lbl and lbl.strip())
            if joined:
                params.append(("labels", joined))
        return self.get_paginated(
            f"/repos/{owner}/{name}/issues",
            params,
            limit=limit,
            max_pages=max_pages,
            item_filter=lambda row: isinstance(row, dict) and "pull_request" not in row,
        )

    def get_issue(self, repo: str, number: int) -> dict[str, Any]:
        owner, name = validate_repo(repo)
        num = validate_positive_int("number", number)
        data = self.get_json(f"/repos/{owner}/{name}/issues/{num}")
        if not isinstance(data, dict):
            raise GhRestError(f"expected JSON object for issue #{num}")
        return data

    def list_pulls(
        self,
        repo: str,
        *,
        state: str = "open",
        head: str | None = None,
        limit: int | None = None,
        max_pages: int | None = None,
    ) -> list[dict[str, Any]]:
        owner, name = validate_repo(repo)
        if state not in ("open", "closed", "all"):
            raise ValueError(f"invalid state: {state!r}")
        per_page = min(100, limit) if (limit is not None and limit > 0) else 100
        params: list[tuple[str, str]] = [("state", state), ("per_page", str(per_page))]
        if head and head.strip():
            raw_head = head.strip()
            qualified_head = raw_head if ":" in raw_head else f"{owner}:{raw_head}"
            params.append(("head", qualified_head))
        return self.get_paginated(
            f"/repos/{owner}/{name}/pulls",
            params,
            limit=limit,
            max_pages=max_pages,
        )

    def get_pull(self, repo: str, number: int) -> dict[str, Any]:
        owner, name = validate_repo(repo)
        num = validate_positive_int("number", number)
        data = self.get_json(f"/repos/{owner}/{name}/pulls/{num}")
        if not isinstance(data, dict):
            raise GhRestError(f"expected JSON object for pull #{num}")
        return data

    def list_comments(
        self,
        repo: str,
        number: int,
        *,
        limit: int | None = None,
        max_pages: int | None = None,
    ) -> list[dict[str, Any]]:
        owner, name = validate_repo(repo)
        num = validate_positive_int("number", number)
        per_page = min(100, limit) if (limit is not None and limit > 0) else 100
        return self.get_paginated(
            f"/repos/{owner}/{name}/issues/{num}/comments",
            [("per_page", str(per_page))],
            limit=limit,
            max_pages=max_pages,
        )

    def list_check_runs(
        self,
        repo: str,
        ref: str,
        *,
        limit: int | None = None,
        max_pages: int | None = None,
    ) -> list[dict[str, Any]]:
        owner, name = validate_repo(repo)
        if not isinstance(ref, str) or not ref.strip():
            raise ValueError("ref must be non-empty")
        encoded_ref = urllib.parse.quote(ref.strip(), safe="")
        per_page = min(100, limit) if (limit is not None and limit > 0) else 100

        def _extract(data: Any) -> list[Any]:
            if not isinstance(data, dict) or not isinstance(data.get("check_runs"), list):
                raise GhRestError("expected JSON object with check_runs array")
            return data["check_runs"]

        return self.get_paginated(
            f"/repos/{owner}/{name}/commits/{encoded_ref}/check-runs",
            [("per_page", str(per_page))],
            limit=limit,
            max_pages=max_pages,
            extract_items=_extract,
        )

    def search_issues(
        self,
        query: str,
        *,
        limit: int | None = None,
        max_pages: int | None = None,
    ) -> list[dict[str, Any]]:
        if not isinstance(query, str) or not query.strip():
            raise ValueError("query must be non-empty")
        per_page = min(100, limit) if (limit is not None and limit > 0) else 100

        def _extract(data: Any) -> list[Any]:
            if not isinstance(data, dict) or not isinstance(data.get("items"), list):
                raise GhRestError("expected JSON object with items array")
            return data["items"]

        return self.get_paginated(
            "/search/issues",
            [("q", query.strip()), ("per_page", str(per_page))],
            limit=limit,
            max_pages=max_pages,
            extract_items=_extract,
        )


def _client(**kwargs: Any) -> GitHubRestClient:
    return GitHubRestClient(**kwargs)


def list_issues(
    repo: str,
    *,
    state: str = "open",
    labels: Iterable[str] | None = None,
    limit: int | None = None,
    max_pages: int | None = None,
    **client_kwargs: Any,
) -> list[dict[str, Any]]:
    return _client(**client_kwargs).list_issues(repo, state=state, labels=labels, limit=limit, max_pages=max_pages)


def get_issue(repo: str, number: int, **client_kwargs: Any) -> dict[str, Any]:
    return _client(**client_kwargs).get_issue(repo, number)


def list_pulls(
    repo: str,
    *,
    state: str = "open",
    head: str | None = None,
    limit: int | None = None,
    max_pages: int | None = None,
    **client_kwargs: Any,
) -> list[dict[str, Any]]:
    return _client(**client_kwargs).list_pulls(repo, state=state, head=head, limit=limit, max_pages=max_pages)


def get_pull(repo: str, number: int, **client_kwargs: Any) -> dict[str, Any]:
    return _client(**client_kwargs).get_pull(repo, number)


def list_comments(
    repo: str,
    number: int,
    *,
    limit: int | None = None,
    max_pages: int | None = None,
    **client_kwargs: Any,
) -> list[dict[str, Any]]:
    return _client(**client_kwargs).list_comments(repo, number, limit=limit, max_pages=max_pages)


def list_check_runs(
    repo: str,
    ref: str,
    *,
    limit: int | None = None,
    max_pages: int | None = None,
    **client_kwargs: Any,
) -> list[dict[str, Any]]:
    return _client(**client_kwargs).list_check_runs(repo, ref, limit=limit, max_pages=max_pages)


def search_issues(
    query: str,
    *,
    limit: int | None = None,
    max_pages: int | None = None,
    **client_kwargs: Any,
) -> list[dict[str, Any]]:
    return _client(**client_kwargs).search_issues(query, limit=limit, max_pages=max_pages)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="gh_rest.py",
        description="GitHub REST API conditional-GET helper with atomic ETag caching.",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    p_issues = sub.add_parser("list-issues", help="List issues (excluding pull requests).")
    p_issues.add_argument("--repo", required=True, help="Repository slug <owner/name>.")
    p_issues.add_argument("--state", choices=("open", "closed", "all"), default="open")
    p_issues.add_argument("--label", action="append", dest="labels", help="Filter by label (repeatable).")
    p_issues.add_argument("--limit", type=int, default=None)
    p_issues.add_argument("--max-pages", type=int, default=None)

    p_issue = sub.add_parser("get-issue", help="Fetch a single issue.")
    p_issue.add_argument("--repo", required=True)
    p_issue.add_argument("--number", type=int, required=True)

    p_pulls = sub.add_parser("list-pulls", help="List pull requests.")
    p_pulls.add_argument("--repo", required=True)
    p_pulls.add_argument("--state", choices=("open", "closed", "all"), default="open")
    p_pulls.add_argument("--head", default=None, help="Head branch (owner:branch or bare branch).")
    p_pulls.add_argument("--limit", type=int, default=None)
    p_pulls.add_argument("--max-pages", type=int, default=None)

    p_pull = sub.add_parser("get-pull", help="Fetch a single pull request.")
    p_pull.add_argument("--repo", required=True)
    p_pull.add_argument("--number", type=int, required=True)

    p_comments = sub.add_parser("list-comments", help="List issue or pull request comments.")
    p_comments.add_argument("--repo", required=True)
    p_comments.add_argument("--number", type=int, required=True)
    p_comments.add_argument("--limit", type=int, default=None)
    p_comments.add_argument("--max-pages", type=int, default=None)

    p_checks = sub.add_parser("list-check-runs", help="List check runs for a commit ref.")
    p_checks.add_argument("--repo", required=True)
    p_checks.add_argument("--ref", required=True)
    p_checks.add_argument("--limit", type=int, default=None)
    p_checks.add_argument("--max-pages", type=int, default=None)

    p_search = sub.add_parser("search-issues", help="Search issues and pull requests via /search/issues.")
    p_search.add_argument("--query", required=True)
    p_search.add_argument("--limit", type=int, default=None)
    p_search.add_argument("--max-pages", type=int, default=None)

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        client = GitHubRestClient()
        if args.command == "list-issues":
            result: Any = client.list_issues(
                args.repo,
                state=args.state,
                labels=args.labels,
                limit=args.limit,
                max_pages=args.max_pages,
            )
        elif args.command == "get-issue":
            result = client.get_issue(args.repo, args.number)
        elif args.command == "list-pulls":
            result = client.list_pulls(
                args.repo,
                state=args.state,
                head=args.head,
                limit=args.limit,
                max_pages=args.max_pages,
            )
        elif args.command == "get-pull":
            result = client.get_pull(args.repo, args.number)
        elif args.command == "list-comments":
            result = client.list_comments(
                args.repo,
                args.number,
                limit=args.limit,
                max_pages=args.max_pages,
            )
        elif args.command == "list-check-runs":
            result = client.list_check_runs(
                args.repo,
                args.ref,
                limit=args.limit,
                max_pages=args.max_pages,
            )
        elif args.command == "search-issues":
            result = client.search_issues(
                args.query,
                limit=args.limit,
                max_pages=args.max_pages,
            )
        else:
            parser.error(f"unknown command: {args.command}")
            return 2
    except ValueError as exc:
        print(f"gh-rest: invalid argument: {redact(str(exc))}", file=sys.stderr)
        return 2
    except GhRestError as exc:
        print(f"gh-rest: {redact(str(exc))}", file=sys.stderr)
        return 1

    json.dump(result, sys.stdout, separators=(",", ":"))
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
