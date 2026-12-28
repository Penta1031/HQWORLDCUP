# 혚쾌 월드컵
https://hqworldcup.vercel.app

- `index.html` 월드컵 화면과 관리자 화면
- `bridge.html` 사용자가 만든 월드컵 관리
- `tw.css` Tailwind 3으로 미리 만든 CSS. `index.html`에 새 클래스를 쓰면 다시 만들어야 해요.

데이터는 Supabase에 있고, 관리자 비밀번호는 서버(Edge Function)에서만 확인해요. 비밀번호를 이 저장소에 적지 마세요.
