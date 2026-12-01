"""KYS sorgu servisi (konteyner): web sayfası + REST API + MCP uç noktası.

Salt okunur çalışır: veritabanı ofiste üretilir (`kys publish`), konteynere bağlanır veya KYS_DB_URL'den indirilir.
Yollar KYS_BASE_PATH altındadır (varsayılan /qa → paktenops.com/qa):
    GET  /qa/                  web uygulaması (KYS_WEB_DIR / web-dist varsa; yoksa eski sade sayfa)
    GET  /qa/app/              eski adres → /qa/ yönlendirmesi
    GET  /qa/api/health        durum (kimlik doğrulamasız)
    GET  /qa/api/stats | documents | documents/{code} | search?q= | references
    POST /qa/api/decisions/check  multipart `file` (xlsx/csv karar matrisi) → satır başına kaynaklı kontrol (JSON);
                               ?format=xlsx Excel döner; ?offset=&limit= parça parça işleme; `results` alanı ile yalnızca Excel üretimi
    POST /qa/api/ask           {"question": "..."} → kaynaklı cevap (KYS_MODEL_QUERY model zinciri; cevapta `model`)
                               İsteğe bağlı BYOK başlıkları: X-LLM-Provider (gemini|anthropic) + X-LLM-Key.
                               Zincir tükenirse 503 {"detail": ..., "code": "MODEL_YOK"}
    GET  /qa/api/processes | processes/{kod}   süreç listesi / adımlar + Mermaid akış metni
    GET  /qa/api/documents/{kod}/pages/{n}.png  PDF sayfası (1 tabanlı)
    GET  /qa/api/review/summary                Onay Kuyruğu özeti (durum/doküman/tip başına sayı) + "yazilabilir"
    GET  /qa/api/review/rules                   önerilen (veya seçilen durumdaki) kurallar; ?status=&doc_code=&
                                               rule_type=&q=&limit=&offset=&include_cancelled=
    POST /qa/api/review/rules/{id}              {action: ONAYLA|DUZELT|REDDET, note?, reviewer?, edits?} — yalnız
                                               KYS_WRITABLE=1 iken yazar; kapalıyken 409 {code:"SALT_OKUNUR"}
    POST /qa/api/review/rules/bulk               {ids:[...], action: ONAYLA|REDDET, note?, reviewer?} (<=200)
    *    /qa/api/rules | findings | analysis/run | decisions | entities/resolutions
                               AI Studio web uygulamasının uçları (bkz. webcompat.py)
    *    /qa/mcp               MCP (Streamable HTTP) — herhangi bir yapay zekâ istemcisi bağlanabilir
"""

import hmac
import json
import logging
import sqlite3
import urllib.request
from contextlib import asynccontextmanager, closing
from importlib import resources
from pathlib import Path
from urllib.parse import quote

from fastapi import Depends, FastAPI, File, Form, Header, HTTPException, Query, Request, UploadFile
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, RedirectResponse, Response
from mcp.server.transport_security import TransportSecuritySettings
from pydantic import BaseModel

from .. import config, db, review
from ..llm import LLMError, LLMUnavailable
from ..process import decisions, flow, matrix_io
from ..query import assistant, catalog, pages
from . import webcompat
from .mcp_server import build_server

log = logging.getLogger("kys.api")


def ensure_db(path: Path, url: str) -> None:
    """DB dosyası yoksa ve KYS_DB_URL verilmişse indirir (R2/S3 imzalı bağlantı, Drive vb.)."""
    if path.exists() or not url:
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".indiriliyor")
    log.info("Veritabanı indiriliyor: %s", url.split("?")[0])
    with urllib.request.urlopen(url, timeout=300) as r, open(tmp, "wb") as f:
        while chunk := r.read(1 << 20):
            f.write(chunk)
    tmp.replace(path)


class AskIn(BaseModel):
    question: str


class ReviewIn(BaseModel):
    action: str
    note: str | None = None
    reviewer: str | None = None
    edits: dict | None = None


class ReviewBulkIn(BaseModel):
    ids: list[int]
    action: str
    note: str | None = None
    reviewer: str | None = None


def _readonly_response() -> JSONResponse:
    return JSONResponse(status_code=409, content={
        "detail": "Bu sunucu salt okunur; onaylar yerel `kys serve` ile yapılır.", "code": "SALT_OKUNUR"})


def _token_ok(header: str | None, token: str) -> bool:
    if not token:
        return True
    supplied = (header or "").removeprefix("Bearer ").strip()
    return hmac.compare_digest(supplied, token)


class _TokenGuard:
    """MCP alt uygulaması için ASGI düzeyinde jeton kontrolü."""

    def __init__(self, app, token: str):
        self.app, self.token = app, token

    async def __call__(self, scope, receive, send):
        if scope["type"] == "http" and self.token:
            headers = dict(scope.get("headers") or [])
            if not _token_ok(headers.get(b"authorization", b"").decode(), self.token):
                await send({"type": "http.response.start", "status": 401,
                            "headers": [(b"content-type", b"application/json")]})
                await send({"type": "http.response.body", "body": b'{"detail":"yetkisiz"}'})
                return
        await self.app(scope, receive, send)


class _UnauthRedirect:
    """Jetonsuz isteği genel adrese (Cloudflare) yönlendirir; yalnız KYS_UNAUTH_REDIRECT tanımlıyken eklenir.

    Cloudflare Worker her isteğe jetonu kendisi ekler; doğrudan Cloud Run adresinden gelen istekte jeton yoktur.
    Böylece doğrudan adres arayüz kabuğunu ve MCP'yi göstermez, kullanıcı Access girişine düşer.
    DİKKAT: Worker'da KYS_TOKEN yoksa genel adres de jetonsuz gelir ve sonsuz yönlendirme oluşur.
    """

    def __init__(self, app, token: str, target: str, open_paths: tuple[str, ...]):
        self.app, self.token, self.target, self.open_paths = app, token, target, open_paths

    async def __call__(self, scope, receive, send):
        if scope["type"] == "http" and scope["path"] not in self.open_paths:
            headers = dict(scope.get("headers") or [])
            if not _token_ok(headers.get(b"authorization", b"").decode(), self.token):
                if scope["method"] in ("GET", "HEAD"):
                    await send({"type": "http.response.start", "status": 302,
                                "headers": [(b"location", self.target.encode()), (b"cache-control", b"no-store")]})
                    await send({"type": "http.response.body", "body": b""})
                else:
                    await send({"type": "http.response.start", "status": 401,
                                "headers": [(b"content-type", b"application/json")]})
                    await send({"type": "http.response.body", "body": b'{"detail":"yetkisiz"}'})
                return
        await self.app(scope, receive, send)


# Web uygulaması API adresi ayarlanmamışsa (localStorage kys_api_base boş) bulunduğu yolun üstünü kullanır:
# https://host/qa/ → https://host/qa (paktenops.com/qa proxy'sinde de çalışır; eski /qa/app/ de aynı). Kullanıcı değer girdiyse dokunmaz.
_API_BASE_SCRIPT = (
    "<script>try{if(!localStorage.getItem('kys_api_base')){localStorage.setItem('kys_api_base',"
    r"location.origin+location.pathname.replace(/\/(app(\/.*)?)?$/,''));}}catch(e){}</script>"
)


def find_web_dir(configured: Path | None) -> Path | None:
    """Derlenmiş web uygulaması klasörü: KYS_WEB_DIR, yoksa /app/web, yoksa yerel web-dist (build_web.py çıktısı)."""
    for cand in (configured, Path("/app/web"), config.LOCAL_HOME / "web-dist"):
        if cand and (cand / "index.html").is_file():
            return cand
    return None


def _add_web_routes(app: FastAPI, base: str, web_dir: Path) -> None:
    """{base}/ adresinde statik web uygulaması. Token istemez (veri API'den token'la gelir).

    Uygulama adres yolu kullanmaz (tek sayfa, durum bellekte); bu yüzden genel bir yakalama rotası yoktur:
    yalnız derleme klasöründeki dosyalar sunulur, {base}/mcp ve {base}/api etkilenmez.
    """
    index_html = (web_dir / "index.html").read_text(encoding="utf-8")
    head = index_html.lower().find("<head>")
    page = (index_html[:head + 6] + _API_BASE_SCRIPT + index_html[head + 6:]) if head >= 0 else _API_BASE_SCRIPT + index_html
    no_cache = {"Cache-Control": "no-cache"}

    @app.get(f"{base}/", include_in_schema=False)
    def app_index():
        return HTMLResponse(page, headers=no_cache)

    @app.get(f"{base}/assets/{{path:path}}", include_in_schema=False)
    def app_asset(path: str):
        f = (web_dir / "assets" / path).resolve()
        if not (f.is_file() and f.is_relative_to(web_dir / "assets")):
            raise HTTPException(404, "Dosya yok")
        return FileResponse(f, headers={"Cache-Control": "public, max-age=31536000, immutable"})

    def add_root_file(f: Path) -> None:
        @app.get(f"{base}/{f.name}", include_in_schema=False)
        def app_root_file():
            return FileResponse(f, headers={"Cache-Control": "public, max-age=3600"})

    for f in sorted(web_dir.iterdir()):  # favicon vb. kök dosyalar
        if f.is_file() and f.name != "index.html":
            add_root_file(f)

    # Eski adres ({base}/app/...) kayıtlı yer imleri için yeni adrese yönlenir.
    @app.get(f"{base}/app", include_in_schema=False)
    @app.get(f"{base}/app/{{path:path}}", include_in_schema=False)
    def app_old_path(path: str = ""):
        return RedirectResponse(f"{base}/")


def create_app(db_path: Path | str | None = None) -> FastAPI:
    s = config.settings
    db_path = Path(db_path or s.db_path)
    base = s.base_path.rstrip("/")
    token = s.access_token

    mcp_server = build_server(db_path)
    security = (TransportSecuritySettings(allowed_hosts=list(s.allowed_hosts))
                if s.allowed_hosts else TransportSecuritySettings(enable_dns_rebinding_protection=False))
    mcp_app = mcp_server.streamable_http_app(streamable_http_path="/mcp", stateless_http=True,
                                             json_response=True, transport_security=security)

    @asynccontextmanager
    async def lifespan(_app):
        ensure_db(db_path, s.db_url)
        if not db_path.exists():
            log.warning("Veritabanı yok: %s (kys publish ile üretip bağlayın)", db_path)
        async with mcp_server.session_manager.run():
            yield

    app = FastAPI(title="KYS Sorgu Servisi", lifespan=lifespan, docs_url=f"{base}/api/docs-ui",
                  openapi_url=f"{base}/api/openapi.json")

    def conn():
        if not db_path.exists():
            raise HTTPException(503, "Veritabanı henüz yüklenmedi")
        with closing(db.connect(db_path, readonly=True, immutable=True)) as c:
            yield c

    def auth(request: Request):
        if not _token_ok(request.headers.get("authorization"), token):
            raise HTTPException(401, "yetkisiz")

    guarded = [Depends(auth)]

    if s.cors_origins:  # boşsa CORS kapalı; kimlik bilgisi (çerez) yok, jeton başlıkla gelir
        app.add_middleware(CORSMiddleware, allow_origins=list(s.cors_origins), allow_credentials=False,
                           allow_methods=["GET", "POST", "OPTIONS"],
                           allow_headers=["Authorization", "Content-Type", "X-LLM-Provider", "X-LLM-Key"])

    if base:
        @app.get("/", include_in_schema=False)  # http://bakim:3007 → /qa/
        @app.get(base, include_in_schema=False)
        def to_index():
            return RedirectResponse(f"{base}/")

    web_dir = find_web_dir(s.web_dir)
    if web_dir:
        _add_web_routes(app, base, web_dir.resolve())
    else:  # derlenmiş arayüz yoksa eski sade sayfa
        @app.get(f"{base}/", response_class=HTMLResponse, include_in_schema=False)
        def index():
            return resources.files("kys").joinpath("api/static/index.html").read_text(encoding="utf-8")

    @app.get(f"{base}/api/health")
    def health():
        return {"ok": db_path.exists(), "auth": bool(token), "model": ",".join(str(m) for m in s.model_query)}

    @app.get(f"{base}/api/stats", dependencies=guarded)
    def stats(c: sqlite3.Connection = Depends(conn)):
        return catalog.stats(c)

    @app.get(f"{base}/api/documents", dependencies=guarded)
    def documents(doc_type: str | None = None, c: sqlite3.Connection = Depends(conn)):
        return catalog.list_documents(c, doc_type)

    @app.get(f"{base}/api/documents/{{code}}", dependencies=guarded)
    def document(code: str, c: sqlite3.Connection = Depends(conn)):
        d = catalog.get_document(c, code)
        if not d:
            raise HTTPException(404, f"Doküman bulunamadı: {code}")
        return d

    @app.get(f"{base}/api/documents/{{code}}/pages/{{name}}", dependencies=guarded)
    def document_page(code: str, name: str, c: sqlite3.Connection = Depends(conn)):
        stem, dot, ext = name.rpartition(".")
        if ext.lower() != "png" or not stem.isdigit():
            raise HTTPException(404, "Sayfa numarası geçersiz")
        png = pages.page_image(c, code, int(stem))
        if png is None:
            raise HTTPException(404, "Sayfa görüntüsü yok (PDF değil veya orijinal dosya/önceden üretilmiş sayfa bulunamadı)")
        return Response(png, media_type="image/png", headers={"Cache-Control": "private, max-age=3600"})

    @app.get(f"{base}/api/processes", dependencies=guarded)
    def processes(c: sqlite3.Connection = Depends(conn)):
        return [{k: v for k, v in p.items() if k != "file_path"} for p in flow.list_processes(c)]

    @app.get(f"{base}/api/processes/{{code}}", dependencies=guarded)
    def process(code: str, c: sqlite3.Connection = Depends(conn)):
        p = catalog.get_process_flow(c, code)
        if not p:
            raise HTTPException(404, f"Süreç bulunamadı: {code}")
        return p

    @app.get(f"{base}/api/search", dependencies=guarded)
    def search(q: str, limit: int = 20, c: sqlite3.Connection = Depends(conn)):
        return catalog.search(c, q, limit=min(limit, 50))

    @app.get(f"{base}/api/references", dependencies=guarded)
    def references(c: sqlite3.Connection = Depends(conn)):
        return catalog.unresolved_references(c)

    @app.get(f"{base}/api/review/summary", dependencies=guarded)
    def review_summary(c: sqlite3.Connection = Depends(conn)):
        return review.summary(c) | {"yazilabilir": s.writable}

    @app.get(f"{base}/api/review/rules", dependencies=guarded)
    def review_rules(status: str | None = "ONERILDI", doc_code: str | None = None, rule_type: str | None = None,
                     q: str | None = None, limit: int = 50, offset: int = 0, include_cancelled: bool = False,
                     c: sqlite3.Connection = Depends(conn)):
        return review.list_rules(c, status=status, doc_code=doc_code, rule_type=rule_type, q=q,
                                 limit=min(max(limit, 1), 200), offset=max(offset, 0),
                                 include_cancelled=include_cancelled)

    @app.post(f"{base}/api/review/rules/bulk", dependencies=guarded)
    def review_rules_bulk(body: ReviewBulkIn):
        if not s.writable:
            return _readonly_response()
        if not db_path.exists():
            raise HTTPException(503, "Veritabanı henüz yüklenmedi")
        with closing(db.connect(db_path)) as c:
            try:
                return {"sonuclar": review.review_bulk(c, body.ids, body.action, note=body.note,
                                                        reviewer=body.reviewer)}
            except LookupError as e:
                raise HTTPException(404, str(e)) from e
            except ValueError as e:
                raise HTTPException(422, str(e)) from e

    @app.post(f"{base}/api/review/rules/{{rule_id}}", dependencies=guarded)
    def review_rule_endpoint(rule_id: int, body: ReviewIn):
        if not s.writable:
            return _readonly_response()
        if not db_path.exists():
            raise HTTPException(503, "Veritabanı henüz yüklenmedi")
        with closing(db.connect(db_path)) as c:
            try:
                return review.review_rule(c, rule_id, body.action, note=body.note, reviewer=body.reviewer,
                                          edits=body.edits)
            except LookupError as e:
                raise HTTPException(404, str(e)) from e
            except ValueError as e:
                raise HTTPException(422, str(e)) from e

    @app.post(f"{base}/api/ask", dependencies=guarded)
    def ask(body: AskIn, c: sqlite3.Connection = Depends(conn),
            provider: str | None = Header(None, alias="X-LLM-Provider"),
            key: str | None = Header(None, alias="X-LLM-Key")):
        if not body.question.strip():
            raise HTTPException(400, "Soru boş")
        byok = None
        if provider or key:
            provider = (provider or "").strip().lower()
            if provider not in config.BYOK_PROVIDERS or not (key or "").strip():
                raise HTTPException(400, "X-LLM-Provider (" + "|".join(config.BYOK_PROVIDERS) + ") ve X-LLM-Key birlikte verilmeli")
            byok = (provider, key.strip())
        try:
            return assistant.ask(c, body.question[:2000], byok=byok)
        except LLMUnavailable as e:
            # Hata metni anahtarı içermez (llm.structured maskeler); yine de BYOK anahtarı ayrıca temizlenir.
            detail = str(e).replace(byok[1], "***") if byok else str(e)
            log.warning("Model zinciri tükendi: %s", detail)
            return JSONResponse(status_code=503, content={
                "detail": "Model şu an kullanılamıyor: " + detail, "code": "MODEL_YOK"})
        except LLMError as e:
            raise HTTPException(502, f"Model cevap veremedi: {e}") from e

    @app.post(f"{base}/api/decisions/check", dependencies=guarded)
    def decisions_check(file: UploadFile = File(...), format: str = Query("json", pattern="^(json|xlsx)$"),
                        offset: int = Query(0, ge=0), limit: int | None = Query(None, ge=1, le=decisions.MAX_ROWS),
                        results: str | None = Form(None), c: sqlite3.Connection = Depends(conn),
                        provider: str | None = Header(None, alias="X-LLM-Provider"),
                        key: str | None = Header(None, alias="X-LLM-Key")):
        """Karar matrisi (xlsx/csv) → her karar için kaynaklı kontrol. Dosya saklanmaz.

        `offset`/`limit` ile satırlar parça parça işlenebilir (uzun istek zaman aşımını önler). `format=xlsx` ile Excel döner;
        `results` (önceden alınmış satır sonuçları JSON listesi) verilirse LLM çağrısı yapılmaz, yalnızca Excel üretilir."""
        data = file.file.read(decisions.MAX_FILE_BYTES + 1)
        filename = file.filename or "matris.xlsx"
        xlsx_headers = {"Content-Disposition": "attachment; filename*=UTF-8''" + quote(Path(filename).stem + "_kontrol.xlsx")}
        xlsx_type = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        byok = None
        try:
            if results is not None:
                try:
                    given = json.loads(results)
                except ValueError as e:
                    raise HTTPException(400, "results geçerli bir JSON değil") from e
                if not isinstance(given, list):
                    raise HTTPException(400, "results bir satır listesi olmalı")
                return Response(decisions.render_results(data, filename, given), media_type=xlsx_type, headers=xlsx_headers)
            if provider or key:
                provider = (provider or "").strip().lower()
                if provider not in config.BYOK_PROVIDERS or not (key or "").strip():
                    raise HTTPException(400, "X-LLM-Provider (" + "|".join(config.BYOK_PROVIDERS) + ") ve X-LLM-Key birlikte verilmeli")
                byok = (provider, key.strip())
            res = decisions.analyze_matrix(c, data, filename, byok=byok, offset=offset, limit=limit)
            if format == "xlsx":
                return Response(matrix_io.render_xlsx(res.parsed, res.rows, res.summary), media_type=xlsx_type,
                                headers=xlsx_headers)
            return res.to_json() | {"aralik": {"baslangic": offset, "adet": len(res.rows), "toplam": res.summary["toplam_satir"]}}
        except decisions.MatrixError as e:
            raise HTTPException(413 if "en çok" in str(e) else 422, str(e)) from e
        except LLMUnavailable as e:
            detail = str(e).replace(byok[1], "***") if byok else str(e)
            log.warning("Model zinciri tükendi: %s", detail)
            return JSONResponse(status_code=503, content={
                "detail": "Model şu an kullanılamıyor: " + detail, "code": "MODEL_YOK"})
        except LLMError as e:
            raise HTTPException(502, f"Model cevap veremedi: {e}") from e

    webcompat.add_routes(app, base, conn, guarded, db_path, s.writable, _readonly_response)

    # API rotaları önce tanımlandı; kalan {base}/* istekleri (yalnızca /mcp) MCP uygulamasına gider.
    app.mount(base or "/", _TokenGuard(mcp_app, token))
    if token and s.unauth_redirect:
        app.add_middleware(_UnauthRedirect, token=token, target=s.unauth_redirect,
                           open_paths=(f"{base}/api/health",))
    return app


app = create_app()
