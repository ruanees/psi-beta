# Migração: do Supabase para Cloudflare + Neon

Sair do Supabase sem reescrever o banco. Os Workers (back, front e backoffice) já estão no Cloudflare; o que sai do Supabase é o Postgres e o login.

```
hoje:     Worker ──REST (PostgREST)──> Supabase Postgres     Worker ──REST──> Supabase Auth (GoTrue)
destino:  Worker ──Hyperdrive (SQL)──> Neon Postgres          login no próprio Worker, senhas e 2FA no Neon
```

**Por que Neon.** O banco do Senda é Postgres de ponta a ponta: 186 funções `security definer`, RLS, `btree_gist`, `pg_trgm` e `unaccent`. O D1 (SQLite) não tem nada disso, e trocar seria reescrever as regras de acesso em TypeScript. O Neon é Postgres gerenciado com plano gratuito. Quando o banco fica parado ele dorme, mas acorda sozinho no primeiro acesso (1 a 2 s): nunca fica pausado esperando alguém clicar, como aconteceu no Supabase. O Hyperdrive, que liga o Worker ao Neon com pool de conexões, também entra no plano gratuito do Cloudflare.

## Fase 0: o banco roda fora do Supabase ✅

- `back/postgres/base.sql` recria num Postgres comum o que o Supabase entrega pronto e as migrations usam:
  - os papéis `anon`, `authenticated` e `service_role`, com os privilégios padrão;
  - o schema `extensions` no caminho de busca;
  - o pedaço do `auth` que o banco lê: `auth.uid()`, `auth.jwt()`, `auth.users` e `auth.mfa_factors`.
- `scripts/provar-postgres.sh` cria um banco vazio, aplica `base.sql`, as 23 migrations e roda as mesmas provas pgTAP da CI. **Resultado: 425 de 425 passam, sem mudar nenhuma migration.**

## Fase 1: o back fala SQL com o Neon (login continua no Supabase)

Muda só `SupabaseService`, o único lugar por onde o back chama o banco. Cada chamada vira uma transação curta pelo Hyperdrive:

```sql
begin;
set local role authenticated;                                   -- ou anon, na sala do paciente
select set_config('request.jwt.claims', '<JWT já validado>', true);
select public.<rpc>(<parâmetro> => $1, ...);
commit;
```

É o mesmo jeito que o PostgREST identifica quem chama, e o mesmo que as provas pgTAP usam.

- Lista de tarefas:
  - [ ] Driver Postgres no Worker (`postgres` com `nodejs_compat`) e binding `HYPERDRIVE` no `wrangler.toml`.
  - [ ] Adaptador `rpc`/`rpcPublica` com o mesmo contrato de hoje: erro do banco vira `ErroBanco(code)` e falha de rede vira `ErroTransporte`. Retornos `setof`, escalar e `jsonb` saem iguais aos do PostgREST.
  - [ ] Chave `BANCO=supabase|neon` na config, para voltar atrás num segundo.
  - [ ] Testes do adaptador contra o Postgres local, com o mesmo cenário das provas.
  - [ ] Ajuste na migration `20261019000001_auditoria_banco`: ela escreve `for role postgres`, e no Neon o dono do banco tem outro nome. Hoje ela já roda no Supabase; a mudança vale só para bancos novos.
- **Quem faz:** dev. **Você:** criar a conta gratuita no Neon (região mais perto do Brasil que o painel oferecer) e a configuração do Hyperdrive no painel do Cloudflare. Passo a passo quando chegar a hora; senha e connection string vão para os segredos, nunca para o chat.

## Fase 2: login próprio no Worker

Troca o `GoTrueService` (REST do Supabase Auth) por rotas do próprio back, com o **mesmo contrato para o front**: `entrar`, `segundo-fator`, `renovar`, `recuperar`, `senha` e `sair`.

- **Senha:** fica em `auth.users.encrypted_password`, conferida no próprio Postgres com `crypt()` do pgcrypto. O hash bcrypt do Supabase confere com `crypt()`, então **ninguém precisa criar senha nova**. O trabalho pesado do bcrypt roda no banco, não no Worker (no plano gratuito, o Worker tem 10 ms de CPU por pedido).
- **Sessão:** JWT curto assinado pelo back (`jose`, que já é usado) e refresh token guardado com hash no banco, que pode ser revogado. Isso fecha o item da auditoria "logout por inatividade não revoga".
- **2FA:** os segredos TOTP vêm de `auth.mfa_factors`, e o código é conferido no Worker (HMAC por WebCrypto). Quem já tem o autenticador configurado continua com ele.
- **"Esqueci a senha":** token de uso único com validade curta, mandado por e-mail. **Depende do domínio próprio** (Cloudflare Email Sending ou Resend, os dois gratuitos no começo). Enquanto não houver domínio, a recuperação é feita por nós pelo backoffice.
- **Limite de tentativas:** contador no banco por e-mail e IP. Fecha o item "Alta" da auditoria (S1).
- **Backoffice:** a função `admin-contas` (a única com chave de serviço) vira funções `plataforma_*` no banco e rotas do back do backoffice. A regra continua sendo `exigir_super()`.

## Fase 3: corte

- [ ] Dia combinado, à noite, com aviso aos psicólogos: Senda em manutenção por 1 a 2 horas.
- [ ] `pg_dump` do Supabase, só dos dados de `public` e `privado` e das colunas de `auth.users` e `auth.mfa_factors` acima.
- [ ] Restaurar no Neon, depois de rodar `base.sql` e as migrations.
- [ ] Conferir as contagens por tabela, entrar com uma conta de teste e rodar a prova pgTAP no Neon.
- [ ] Virar `BANCO=neon` e o login novo. Todo mundo entra de novo uma vez, porque o JWT muda de emissor; a senha é a mesma.
- [ ] Manter o Supabase parado, sem apagar, por 30 dias, para poder voltar.

## Fase 4: limpeza

- Tirar `@supabase/supabase-js`, o `SUPABASE_*` da config e o passo `supabase db push` do `publicar`. As migrations passam a ser aplicadas no Neon por `psql`, com o mesmo registro de quais já rodaram.
- CI: a prova do banco passa a ser `scripts/provar-postgres.sh`, num Postgres comum, sem Docker nem imagem do Supabase. Fica mais rápida e sem o erro 429 do Docker Hub.
- Backup: o Neon gratuito guarda só algumas horas de histórico para restaurar. Para clientes pagantes, vale o plano pago dele ou um `pg_dump` diário num bucket R2 (gratuito até 10 GB).

## Riscos e decisões em aberto

| Risco | Como fica |
|---|---|
| CPU do Worker no plano gratuito (10 ms) | bcrypt roda no Postgres; o resto (JWT, HMAC) cabe com folga. Medir na Fase 1. |
| E-mail de recuperação de senha sem domínio | Depende do domínio, que já é o primeiro passo do caminho crítico. Até lá, recuperação pelo backoffice. |
| Neon dormindo | O primeiro acesso depois de 5 min parado leva 1 a 2 s a mais. Aceitável no beta. |
| Voltar atrás | Chave `BANCO` na Fase 1 e o Supabase guardado 30 dias depois do corte. |
| Dois repositórios | O backoffice também muda, na Fase 2. Combinar com o sócio antes de começar. |

## Estimativa

| Fase | Desenvolvimento |
|---|---|
| 0. Banco fora do Supabase | feito |
| 1. Back no Neon | 3 a 5 dias |
| 2. Login próprio + backoffice | 1,5 a 2 semanas |
| 3. Corte | 1 noite, mais o ensaio antes |
| 4. Limpeza | 1 a 2 dias |
