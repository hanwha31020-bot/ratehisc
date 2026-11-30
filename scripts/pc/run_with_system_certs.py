"""PC(Windows, 회사 보안 소프트웨어 환경)에서 기존 수집 스크립트를 수정 없이 돌리기 위한 실행 래퍼.

사용법:  python scripts/pc/run_with_system_certs.py scripts/fetch_rates.py [인자...]

왜 필요한가
  1) 이 PC는 보안 소프트웨어(Somansa)가 모든 HTTPS 인증서를 다시 서명한다. Windows는 그 루트 인증서를
     신뢰하지만 Python(certifi)은 모르므로 `truststore`로 Windows 인증서 저장소를 쓰게 한다.
  2) kofiabond.or.kr 은 작은 DH 키를 쓴다(브라우저는 허용). 최신 OpenSSL 기본 보안 수준(2)은 이를 거부하므로
     (DH_KEY_TOO_SMALL) 수집용 연결에 한해 보안 수준을 1로 낮춘다.
GitHub Actions(리눅스)에서는 쓰지 않는다. 실행할 스크립트 자체는 건드리지 않는다.
"""
from __future__ import annotations

import runpy
import sys


def _patch_tls() -> None:
    import truststore

    truststore.inject_into_ssl()

    import urllib3.connection
    import urllib3.util
    import urllib3.util.ssl_ as ssl_mod

    original = ssl_mod.create_urllib3_context

    def patched(*args, **kwargs):
        ctx = original(*args, **kwargs)
        ctx.set_ciphers("DEFAULT:@SECLEVEL=1")
        return ctx

    ssl_mod.create_urllib3_context = patched
    urllib3.util.create_urllib3_context = patched
    urllib3.connection.create_urllib3_context = patched


def main() -> int:
    if len(sys.argv) < 2:
        print("사용법: run_with_system_certs.py <실행할 스크립트> [인자...]")
        return 2
    _patch_tls()
    target = sys.argv[1]
    sys.argv = sys.argv[1:]
    runpy.run_path(target, run_name="__main__")
    return 0


if __name__ == "__main__":
    sys.exit(main())
