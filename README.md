# 혚쾌 월드컵
https://hqworldcup.vercel.app

- `index.html` 월드컵 화면과 관리자 화면
- `bridge.html` 사용자가 만든 월드컵 관리
- `tw.css` Tailwind 3으로 미리 만든 CSS. `index.html`에 새 클래스를 쓰면 다시 만들어야 해요.

데이터는 Supabase에 있고, 관리자 비밀번호는 서버(Edge Function)에서만 확인해요. 비밀번호를 이 저장소에 적지 마세요.

## 같이 보는 방 (`live.html`)
- 방장 링크로 방을 만들고, 초대 링크를 받은 사람만 들어와요. 사이트 목록에는 안 나와요.
- `live/*.bin` 영상·제목은 암호화돼 있어요. 여는 열쇠는 링크의 `#` 뒤에만 있으니 **방장 링크와 열쇠를 이 저장소에 적지 마세요.**
- `live.sql` 방·투표·채팅을 처리하는 Supabase 함수. 채팅과 표는 0.9초마다 모아서 보내요.
