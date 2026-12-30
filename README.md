# ⚡ Bot Huntera Idle — Native Nim Engine (ARC/ORC)

Multi-account automation engine for **Huntera Idle** rewritten in native **Nim 2.2** with zero-overhead memory management (`--mm:orc`), asynchronous WebSocket, custom XORShift cipher, and complete parity with Go and Rust implementations.

---

## 🚀 Características & Paridade 100%

- **Protocolo Binário Huntera**: Enquadramento `[seed: u32 LE][flags: u8][payload]` com cifra XORShift (`ZE = 1213550164`), compressão Deflate via `zippy` e decodificação JSON de opcodes.
- **Party Coordinator**: Suporte a time cooperativo de 4 vocações (Leader convida e inicia caçadas, Followers aceitam convites e seguem líder automaticamente).
- **REST Session Ticket**: Autenticação REST em `/api/auth/login`, listagem de personagens em `/api/characters`, e emissão de ticket em `/api/game-tickets`.
- **Pacing Orgânico Anti-Detecção**: Jitter gaussiano contínuo (1.2s - 1.8s) sem paradas offline forçadas.
- **Dashboard Telemetria HTTP (Porta 3000)**: Status JSON em `/api/status`, injeção de tickets em `/api/ticket`.

---

## 🛠️ Compilação Cruzada (Cross-Compilation via Zig)

```bash
nim c --os:linux --cpu:amd64 --gcc.exe:zigcc-linux-gnu.bat --gcc.linkerexe:zigcc-linux-gnu.bat -d:ssl -d:release -o:bot-huntera-linux-nim main.nim
```

---

## ⚙️ Configuração

Copie o arquivo `accounts.example.json` para `accounts.json` e configure suas credenciais:

```bash
cp accounts.example.json accounts.json
```

## Mini IA especialista neste programa

Este programa tem uma mini IA dentro dele (`mini_ia.nim`), especialista somente nele: nao conversa, nao sabe do mundo e nao muda nenhuma regra do programa. Ela le medidas internas e ajusta a base do backoff de reconexao (o teto exponencial de 120s continua), dentro do limite 5000..30000 ms (padrao 10000 sem dados, comportamento atual preservado). Pesos ternarios -1/0/+1 (1,58 bit, empacotados 5 por byte), inferencia por soma/subtracao e aprendizado com o resultado do ajuste (`registrarResultado`). Teste: `nim c --mm:orc -d:release -r testar_mini_ia.nim`.

**Log da mini IA:** cada aprendizado anexa uma linha legível em
`mini_ia.log` (caminho parametrizável em `novaMiniIa*(caminhoLog)`):
`ts=<epoch> entradas=<csv> ajuste=<saida> resultado=bom|ruim pesos=<hex ternário>`.
Ao abrir, a mini IA relê o log e retoma os pesos da última linha
válida, sem perder o que coletou; apagar o arquivo zera o aprendizado.
Aprendizado ligado no loop: o sinal e o resultado real da reconexao
apos o backoff (`connectOnce` conectou = bom, falhou = ruim), com
falhas seguidas, latencia do login, sessoes estaveis e tamanho da
party alimentando as entradas.
