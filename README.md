# test-script

개인용 설치 스크립트 모음. 한 줄 명령으로 내려받아 바로 실행한다.

| 스크립트 | 대상 | 하는 일 |
|---|---|---|
| [`setup-windows-ssh.ps1`](setup-windows-ssh.ps1) | Windows 10(1809 이상) · 11 | OpenSSH 서버를 켜고 원격 접속을 준비 |

## Windows: SSH 서버 설정 (`setup-windows-ssh.ps1`)

**관리자 PowerShell**(시작 버튼 오른쪽 클릭 → 터미널(관리자))에서 실행한다. 이미 된 단계는 건너뛰므로 여러 번 실행해도 안전하다.

Windows에는 bash가 없어서 `curl … | bash` 대신 PowerShell의 `irm … | iex`(내려받아 바로 실행)를 쓴다.

```powershell
# 기본: OpenSSH 서버 설치·자동 시작, 22번 방화벽 규칙(도메인·개인 네트워크), SSH 기본 셸을 PowerShell로
irm https://raw.githubusercontent.com/Castor103/test-script/main/setup-windows-ssh.ps1 | iex

# 공개 키 등록 + 비밀번호 로그인 끄기 (키 로그인이 되는 것을 먼저 확인하고 끄는 것을 권장)
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/Castor103/test-script/main/setup-windows-ssh.ps1))) -PublicKey "ssh-ed25519 AAAA... user@host" -DisablePasswordAuth

# VM이나 믿을 수 있는 망: 공용(Public)으로 잡힌 네트워크를 개인(Private)으로 바꾸고 원격 데스크톱도 켬
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/Castor103/test-script/main/setup-windows-ssh.ps1))) -SetPrivateNetwork -EnableRdp

# 문제 확인용: 실행 전체를 로그 파일로 남김 (끝에 로그 경로를 표시)
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/Castor103/test-script/main/setup-windows-ssh.ps1))) -Log
```

옵션을 넘길 때는 `irm … | iex` 대신 `& ([scriptblock]::Create((irm …))) -옵션` 형식을 쓴다.

| 옵션 | 내용 |
|------|------|
| `-PublicKey "<키>"` | 공개 키 한 줄(`~/.ssh/*.pub` 내용)을 등록. 관리자 계정이면 `%ProgramData%\ssh\administrators_authorized_keys`에 넣고 권한을 Administrators · SYSTEM으로 제한, 아니면 `%USERPROFILE%\.ssh\authorized_keys` |
| `-DisablePasswordAuth` | `sshd_config`에 `PasswordAuthentication no`를 넣고 sshd를 재시작. 현재 계정에 등록된 키가 없으면 잠김을 막으려고 건너뜀 |
| `-EnableRdp` | 원격 데스크톱과 방화벽 규칙 켜기(Pro · Enterprise). 방화벽 범위는 SSH와 같음 |
| `-SetPrivateNetwork` | 공용(Public) 네트워크 프로필을 개인(Private)으로 변경. 믿을 수 있는 망이나 VM에서만 |
| `-AllowPublicNetwork` | 공용 네트워크에서도 SSH(와 `-EnableRdp` 시 원격 데스크톱)를 엶. 꼭 필요할 때만 |
| `-DefaultShell` | `powershell`(기본) · `pwsh` · `cmd` · `keep` |
| `-Log` | 실행 전체(출력 · 오류)를 `%TEMP%\setup-windows-ssh_<시각>.log`에 기록. 안 주면 로그를 남기지 않고 동작은 같음 |
| `-LogFile "<경로>"` | 로그를 지정한 경로에 기록(`-Log` 포함) |

- 마지막에 서비스 실행, 22번 수신, 방화벽, 네트워크 프로필, 비밀번호 로그인 상태를 확인하고 `ssh <계정>@<IP>` 접속 명령을 보여 준다
- 로그인은 Windows 계정 이름으로 한다. Microsoft 계정이면 PIN이 아니라 계정 비밀번호를 쓴다
- macOS · Linux에서 공개 키 확인: `cat ~/.ssh/id_ed25519.pub`
- 그래도 접속이 타임아웃이면 중간 망이나 하이퍼바이저(예: Proxmox)의 VM 방화벽을 확인한다

### 보안 기본값

- SSH(22번)는 **도메인 · 개인 네트워크에서만** 열린다. 카페 · 공항 같은 공용 Wi-Fi에서는 닫혀 있다
  - 공용 네트워크로 잡힌 PC나 VM에서 실행하면 확인 단계에서 경고를 띄운다
  - 믿을 수 있는 망이면 `-SetPrivateNetwork`로 개인 네트워크로 바꾸고, 공용 네트워크에서 꼭 열어야 할 때만 `-AllowPublicNetwork`를 쓴다
- Windows SSH 서버는 기본으로 비밀번호 로그인을 허용한다. 키 로그인을 확인한 뒤 `-DisablePasswordAuth`로 끄는 것을 권장한다
  - 바꾸기 전에 `sshd_config`를 `sshd_config.bak-<시각>`으로 백업하고, `sshd -t` 검사에 실패하면 백업으로 되돌린다
  - SSH 세션 안에서 실행하면 sshd 재시작 때 세션이 끊길 수 있다. 키로 다시 접속하면 된다
- `irm … | iex`는 내려받은 내용을 관리자 권한으로 바로 실행한다
  - 실행 전에 내용을 보려면 `irm <주소>`만 먼저 실행한다
  - 특정 버전으로 고정하려면 주소의 `main`을 커밋 해시로 바꾼다

### 검증

| 날짜 | 환경 | 확인한 것 |
|---|---|---|
| 2026-10-23 | Windows 11 Pro VM(PowerShell 5.1), 깨끗한 Windows 11 노트북 | 처음 설치부터 다른 머신의 공개 키 로그인까지 (보안 기본값 변경 전 버전) |
| 2026-12-04 | Windows 11 Pro VM(빌드 26300, PowerShell 5.1, OpenSSH 9.5p2) | 기본 실행 시 방화벽 범위 `Any` → `Domain, Private`, 재실행 시 변경 없음, `-EnableRdp` 규칙 범위, `-DisablePasswordAuth` 적용 뒤 키 로그인 유지 · 비밀번호 방식 제거 · 재실행 시 sshd 재시작 없음, `-AllowPublicNetwork`로 `Any` 복귀 |

- `sshd_config` 수정 로직(삽입 · 교체 · 이미 적용 · `Match` 없음 · 키 없음 · 검사 실패 시 원복 · `Match` 안의 `yes` 경고)과 공용 네트워크 경고는 macOS의 PowerShell 7에서 Windows 명령을 가짜로 바꿔 시험했다
- 아직 실제로 실행해 보지 않은 경로: 스크립트 `-PublicKey`의 키 등록(같은 방식을 수동 명령으로 확인함), 공용 네트워크 상태의 실기 경고
