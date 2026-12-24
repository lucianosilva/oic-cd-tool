# Manual do OIC CD Tool

## 1. Preparar o OIC (uma vez por ambiente)

Feito por um administrador do domínio de identidade do OCI IAM.

1. Crie uma **aplicação confidencial** com os grants **Authorization Code** e **Refresh Token**.
2. Em *Resources*, adicione a aplicação do Oracle Integration do ambiente e anote o **scope** (termina em `/ic/api/` ou `urn:opc:resource:consumer::all`).
3. Em *Redirect URL*, cadastre a Redirect URI mostrada em **Configurações e usuários** na ferramenta.
4. Anote o **Client ID** e o **Client Secret**.
5. Garanta que cada pessoa tenha os papéis do Oracle Integration no domínio: a ferramenta age com as permissões dela.

Referência: [Call the Developer APIs with Authorization Code](https://docs.oracle.com/en/cloud/paas/application-integration/integrations-user/call-developer-apis-authorization-code.html).

## 2. Cadastrar o ambiente na ferramenta

| Campo | O que preencher |
| --- | --- |
| URL base | *Design-time URL* do OIC, sem barra no final |
| Service instance | nome mostrado na tela *About* do OIC |
| URL do domínio de identidade | *Domain URL* do IAM |
| Client ID / Secret | os da aplicação confidencial |
| Scope | o anotado acima, **sem** `offline_access` (a ferramenta acrescenta) |

## 3. Papéis

| Papel | Pode |
| --- | --- |
| Administrador da plataforma | configuração inicial, organizações, projetos, usuários |
| `PROJECT_ADMIN` | membros, ambientes e ajustes do projeto |
| `DEVELOPER` | criar versões, abrir review, publicar em DEV |
| `REVIEWER` | aprovar ou pedir ajustes em mudanças de outras pessoas |
| `RELEASE_MANAGER` | publicar em TEST e PROD, promover lookups |
| `VIEWER` | consultar e baixar |

## 4. Fluxo do dia a dia

1. **Conectar ao OIC** no ambiente (cada usuário, com a própria conta).
2. **Atualizar metadados** para espelhar o que existe no ambiente.

   ![Artefatos](img/artifacts.png)

3. Abrir um artefato e **criar versão**, com uma mensagem sobre a mudança. Também é possível enviar um `.iar` exportado à mão.
4. **Comparar** duas versões e **abrir code review**.
5. Outra pessoa revisa, comenta e aprova.
6. **Publicar** no ambiente de destino. Produção pede confirmação digitando o código do ambiente.

## 5. Promover uma lookup

1. Em **Promover lookups**, escolha a lookup, a origem e o destino.
2. A tela mostra o que é novo na origem, o que tem valor diferente e o que só existe no destino.
3. Marque o que levar e ajuste valores, se o destino precisar de um valor próprio.
4. Se o destino for produção e o projeto exigir aprovação, **Enviar para aprovação**. Um revisor que não preparou a seleção aprova ou pede ajuste. Mudar a seleção cancela a aprovação.
5. **Aplicar**. Se o destino mudou depois da comparação, a ferramenta recusa e pede nova comparação. Um backup é guardado antes.

![Promoção de lookup](img/lookup-promotion.png)

### Aprovação para produção

Todo projeto nasce com **Exigir aprovação para produção = Sim**. Ela vale para publicação de versões e para lookups.

- Só o **administrador da plataforma** desliga, e precisa escrever uma justificativa, que fica na auditoria (`APPROVAL_DISABLED`).
- O administrador do projeto pode ligar de novo.
- Com a exigência ativa na organização, só o administrador da plataforma muda o destino ou o estágio de um ambiente PROD.

### Movimentação entre ambientes

A publicação vale em qualquer direção (DEV → TEST, DEV → PROD, TEST → PROD e o caminho de volta). Gravar em PROD exige aprovação quando o projeto pedir.

- A página de cada artefato mostra o **histórico de movimentação**: de onde para onde, quando, quem, resultado e o erro, se falhou.
- A página **Ambientes** e o aviso no topo das páginas mostram a última atualização dos artefatos e a última publicação.

### Quando a publicação falha

A tela avisa e o destino fica como estava: se a nova versão chegou a ser importada e a ativação falhou, o backup é gravado de volta e a versão anterior é reativada. Se não for possível confirmar o estado, o aviso começa com **ATENÇÃO** e pede conferência no OIC. Um artefato que não existia no destino e não ativou fica lá, inativo.

### Antes e depois das lookups

Cada gravação bem-sucedida registra, por linha e coluna: valor antes, valor na origem, valor gravado, se foi editado, quem preparou, quem aprovou e quem aplicou. Está em **Auditoria → Valores de lookup: antes e depois**.

## 6. Primeiro teste em um OIC real

Faça em um ambiente de **desenvolvimento**, com artefatos descartáveis, nesta ordem:

1. Conectar ao OIC.
2. Atualizar metadados, com um projeto de integrações soltas e outro ligado a um *Project*.
3. Baixar uma integração e uma lookup.
4. Criar uma versão, alterar a integração no OIC, criar outra versão e comparar.
5. Publicar uma integração de teste em outro ambiente.
6. Promover uma lookup de teste.
7. Substituir uma integração existente dentro de um *Project*.

Se um passo falhar, anote a mensagem (sem tokens nem segredos) e abra uma *issue*.
