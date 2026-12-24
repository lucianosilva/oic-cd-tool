# OIC CD Tool

Versionamento, code review e promoção de artefatos do **Oracle Integration Cloud (Gen 3)**, feito em Oracle APEX 26.1 e PL/SQL. Instala em um Autonomous Database **Always Free**, sem servidor externo.

> Versão inicial (MVP). Testada contra um OIC **simulado**; ainda não validada em uma instância real. Projeto independente, sem vínculo com a Oracle.

![Comparação de versões](docs/img/compare.png)

## O que faz

- Organizações, projetos e ambientes, para integrações soltas e dentro de *Projects* do OIC.
- Papéis por projeto e login individual no OIC (OAuth authorization code), para cada ação sair no nome de quem fez.
- Atualização de metadados (integrações, lookups, bibliotecas, conexões) para tabelas, e download dos artefatos.
- Versões guardadas, comparação entre elas (resumo do que mudou e lado a lado) e code review com aprovação.
- Publicação entre ambientes, com backup antes de substituir.
- Publicação em qualquer direção entre DEV, TEST e PROD, com histórico de movimentação por artefato e data da última atualização de cada ambiente.
- Se a publicação falhar, o destino é mantido (ou restaurado do backup) e a tela avisa.
- Auditoria de antes e depois de cada valor de lookup gravado.
- Aprovação obrigatória para gravar em produção (publicação e lookups), ligada por padrão.
- Promoção de lookups linha a linha: você escolhe o que levar e os demais valores do destino ficam como estão.

## Como o `.iar` é comparado

O `.iar` é um ZIP com XML, XSLT, JCA, WSDL, XSD e propriedades. A ferramenta abre o arquivo dentro do banco, ignora diferenças de exportação (datas, identificadores gerados, ordem de atributos, pastas com número de versão) e compara arquivo a arquivo. Um resumo destaca atividades, mapeamentos, conexões, propriedades e lookups.

## Começando

- [Instalação da aplicação](apex/README.md)
- [Manual de uso e configuração do OIC](docs/manual.md)
- [Desenho da solução](docs/superpowers/specs/2026-12-23-oic-cd-tool-design.md)

## Limitações conhecidas

- Não publica projetos inteiros (`.car`) nem conexões.
- Substituir integração ou restaurar lookup **dentro de um Project** usa um endpoint que não encontramos na documentação pública; precisa ser confirmado em um OIC real.
- Um administrador de projeto ainda pode contornar a regra de "ninguém aprova a própria mudança" criando um segundo usuário.
- Parte dos textos gerados pelo banco (comparação e resumo) ainda está em inglês.

## Testes

`mock/oic_mock.py` simula o OIC e o domínio de identidade a partir da documentação pública. Os scripts em `tests/` rodam no SQL*Plus contra esse simulador.

## Licença

[Apache 2.0](LICENSE)
