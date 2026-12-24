# Aplicação APEX do OIC CD Tool

Aplicação Oracle APEX 26.1 (interface em português), instalável em um Autonomous Database Always Free.

| Arquivo | Uso |
| --- | --- |
| `oic-cd-tool/` | Código-fonte da aplicação em APEXlang (26.1). Importado com SQLcl. |
| `f100.sql` | Export clássico da mesma aplicação. Importado pelo App Builder. |

## Pré-requisitos

- APEX 26.1 e um workspace ligado ao schema da aplicação.
- Privilégio, concedido por um DBA (`ADMIN` no Autonomous): `grant execute on sys.dbms_crypto to <schema>;`
- ORDS (já incluído no Autonomous Database).
- Fora do Autonomous: ACL de rede liberando os hosts do OIC e do domínio de identidade.

## Instalação

1. Conectado como o schema da aplicação, dentro da pasta `db/`, execute:

   ```sql
   @install.sql
   ```

2. Importe a aplicação por **uma** das opções.

   SQLcl (26.1 ou mais novo), a partir da raiz do repositório:

   ```
   apex import -input apex/oic-cd-tool -workspace <WORKSPACE> -schema <SCHEMA>
   ```

   O `-schema` e o `-workspace` substituem os valores de `oic-cd-tool/deployments/default.json` (workspace `OCD`, schema `OCD`, aplicação 100).

   App Builder: **Import** → `apex/f100.sql` → escolha o schema da aplicação.

3. **Abra a aplicação imediatamente.** Enquanto não existir um administrador, a tela de configuração inicial é pública: a primeira pessoa que acessar vira administradora da plataforma.

## Atualizando uma instalação anterior

Se o banco foi instalado antes da aprovação de lookups ou do histórico de movimentação, dentro de `db/` execute `@upgrade_1_1.sql` e importe a aplicação novamente.

## Primeiro uso

1. Crie o administrador e a primeira organização.
2. Confira em **Configurações e usuários** a *Redirect URI*. O padrão é `https://<host>/ords/<alias do schema>/ocd/oauth/callback`.
3. No domínio de identidade do OCI IAM, na aplicação confidencial usada pelo OIC, habilite o grant *Authorization Code* (e *Refresh Token*) e cadastre **exatamente** essa Redirect URI.
4. Crie um projeto, cadastre os ambientes (o *client secret* só pode ser gravado, nunca é exibido) e adicione os membros.
5. Cada usuário entra com a senha temporária, troca a senha e usa **Conectar ao OIC** em cada ambiente. A partir daí as ações no OIC são feitas com o usuário dele.

## Como funciona o retorno do OAuth

O domínio de identidade devolve o navegador com `code` e `state` na URL. Uma página APEX não serve como Redirect URI direta: sem o identificador de sessão na URL, o APEX pede login de novo. Por isso o `db/04_ords.sql` publica um endpoint ORDS (`/ocd/oauth/callback`) que apenas localiza, pelo `state` (uso único, 15 minutos), a sessão que iniciou a autorização e redireciona para a página 30. A troca do `code` por token acontece lá, com o usuário autenticado.

Se o ORDS tiver um alias de schema diferente, ajuste a Redirect URI em **Configurações e usuários** e no domínio de identidade.

## Segurança

- Autenticação própria (`ocd_sec.authenticate`), com troca obrigatória da senha temporária.
- Páginas e processos protegidos por esquemas de autorização no servidor, além das validações dos pacotes PL/SQL.
- Proteção de estado de sessão (checksum) nos identificadores passados por URL, e conferência de que pertencem a um projeto do usuário.
- Publicação em produção exige digitar o código do ambiente e confirmar.

## Observações

- As mensagens nativas do APEX (paginação de relatórios, erros do motor) aparecem em português somente se a tradução `pt-br` estiver instalada na instância.
- Para alterar a aplicação: edite no App Builder e reexporte, ou edite os arquivos `.apx` e rode `apex validate` antes do `apex import`.
