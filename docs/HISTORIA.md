# História do projeto

## Sessão de 30 de novembro a 1 de dezembro de 2026 (versões 1.4.8 a 1.5.11)

### O que foi pedido

1. Trocar o nome técnico "myvideos131" no cabeçalho do dashboard do PC por algo fácil de perceber.
2. Perguntas sem alteração de código:
   - Se a solução podia ser partilhada com a comunidade. Ficou decidido deixar como está por agora.
   - Se já existe o Kodi 22 e se vai sair mais alguma versão do Kodi 21.
3. Mostrar no PC a fanart, os posters e os ratings da biblioteca, poder atualizar os ratings, e controlar os trailers. O objetivo principal era substituir o trailer escolhido pelo scraper.
4. Escolher o trailer também na TV, e ter "Watch trailer" no menu de contexto.
5. Ordenar a biblioteca no PC (rating, data, etc.).
6. Um filme novo (Whalefall) aparecia no PC mas não no histórico. Pedido também para os títulos novos ficarem marcados como "new".
7. Quando o Kodi arranca antes de a TV ter rede, fica sem biblioteca até ser reiniciado.
8. Forçar o refresh dos ratings, e escolher que rating aparece (IMDb, TMDB ou misto). IMDb por omissão.
9. Erro ao fazer refresh dos ratings ("Unexpected Kodi rating table … no media_id").
10. O filme que estava a ser visto aparecia como "Not yet" na biblioteca do PC.

### O que foi feito, por versão

| Versão | O quê |
|---|---|
| Setup 1.4.8 | O cabeçalho do dashboard diz "Kodi 21 library". O nome da base de dados fica numa dica (tooltip). |
| Setup 1.5.0 / 1.5.1 | Posters na lista da biblioteca e janela de detalhe (fanart, ratings com ligação ao IMDb/TMDB, sinopse, elenco, temporadas, trailer). "Refresh ratings": filmes via Radarr (IMDb e TMDB), séries via TMDB com chave gratuita. Refresh semanal pelo agente do PC. |
| Setup 1.5.2 | Correção: o agente do PC parou (as cópias de segurança deixaram de correr) porque carregava scripts que o instalador não copiava. |
| Setup 1.5.3 | Escolha do trailer no PC: lista os trailers do YouTube que o TMDB conhece, com pré-visualização. |
| 1.5.4 (add-on e setup) | Escolha do trailer na TV (menu de contexto "Choose trailer" nos filmes do Kodi, e em Library > Movies no add-on). As escolhas ficam numa tabela partilhada. |
| Setup 1.5.5 | Ordenação da biblioteca no PC (título, rating, ano, data de adição, última vez visto, progresso), guardada no browser. |
| Add-on 1.5.6 | "Watch trailer" no menu de contexto dos filmes que têm trailer. |
| 1.5.7 (add-on e setup) | O histórico volta a registar filmes e séries novos. O PC preenche o que faltou nas duas semanas anteriores. Marca "New" (adicionado há menos de 7 dias e não visto) na TV e no PC, com filtro no PC. |
| Add-on 1.5.8 | No arranque sem rede, o add-on espera até 2 minutos pelo servidor. Se o Kodi já tiver ficado sem biblioteca, avisa e propõe fechar o Kodi. |
| Setup 1.5.9 | Opção "Rating shown in Kodi": IMDb por omissão (TMDB quando não há IMDb), TMDB primeiro, ou a escolha do scraper. |
| Setup 1.5.10 | Correção do erro do Refresh ratings e de outros três sítios com o mesmo defeito. |
| Setup 1.5.11 | A biblioteca do PC mostra "Playing 52% · nome da TV" nos títulos que estão a passar numa TV. |

### Decisões técnicas e porquê

**Ratings, posters e escolha do rating**
- **Reutilizar o que o Kodi já guardou.** Posters, fanart, ratings e elenco são lidos das tabelas do Kodi, sem novo scraping, porque o Kodi já fez esse trabalho.
- **Ratings só atualizados ou acrescentados.** Nunca se apaga nada, e o refresh recusa versões da base de dados do Kodi para as quais não foi escrito, para não estragar a biblioteca partilhada se o esquema mudar.
- **Ratings dos filmes vêm do Radarr.** O Radarr já tem IMDb e TMDB de todos os filmes, num só pedido. O TMDB fica para as séries e para os filmes que o Radarr não tem.
- **"Rating shown in Kodi".** O Kodi mostra um único rating por título (o "principal"). A opção apenas muda para qual linha da tabela de ratings ele aponta.
  - **Sem média.** Não foi feita uma média IMDb/TMDB porque o Kodi a mostraria como se fosse um dos dois, sem dizer que era média.
  - **Títulos novos.** O agente do PC aplica a escolha em cada execução, para que os títulos novos fiquem logo com ela.

**Trailers**
- **Escolhas numa tabela partilhada no servidor.** As escolhas ficam guardadas pelo identificador TMDB, porque um novo scraping do Kodi substitui o trailer. O agente do PC repõe a escolha e atualiza também o `.nfo`, para que um "refresh" no Kodi não a desfaça.
- **Chave do TMDB partilhada pelo servidor.** É publicada no servidor da rede de casa, legível só pela conta das TVs, porque a TV também precisa de listar trailers.
- **Formato do caminho do YouTube.** Mantém-se o formato do link que já existia no filme, para não quebrar configurações do add-on do YouTube que já funcionavam.

**Histórico**
- **Registo no UPDATE.** O Kodi adiciona um título em dois passos: primeiro insere uma linha vazia e depois preenche o nome. O histórico registava no primeiro passo, por isso os filmes e séries nunca apareciam e os episódios apareciam como "S0?E0?". Os gatilhos passaram a registar quando o nome é preenchido.
- **Reparação no PC.** Uma função apaga as entradas "S0?E0?" e acrescenta as adições em falta, com a data em que o Kodi as adicionou. Compara pelos nomes, para nunca duplicar.

**Kodi sem rede no arranque**
- O Kodi só abre a base de dados partilhada quando arranca, e no Android não se consegue reiniciar sozinho.
- **Espera e aviso.** O add-on espera pela rede antes de oferecer a biblioteca local. Se o Kodi já tiver ficado com a biblioteca vazia, propõe fechar (o utilizador reabre-o à mão).
- **"Later".** Se a resposta for "Later", as tarefas automáticas da biblioteca não correm, para não ficarem registadas como feitas sobre uma biblioteca que o Kodi não abriu.

**"Playing" na biblioteca do PC**
- O Kodi só grava o progresso quando a reprodução para.
- O estado "a ver agora" usa o que cada TV já envia por minuto (título e progresso) e compara-o com o título e o ano da biblioteca. Não foi preciso mudar o add-on.

**Agente e instalador**
- **Carregamento condicional.** O agente do PC só carrega os scripts extra se existirem, para que as cópias de segurança nunca parem por falta de uma funcionalidade secundária.
- **Teste da lista de cópia.** Um teste confirma que o instalador copia tudo o que o agente carrega. Foi a causa da falha da 1.5.1.

**Pormenores de PowerShell 5.1**
- **Números.** Usa-se sempre a cultura invariante para escrever números em SQL, porque o Windows em português usa vírgula decimal.
- **Caminhos.** Compara-se a forma completa dos caminhos dos dois lados, porque os nomes curtos 8.3 falharam no servidor de CI.
- **Resultados das queries.** A função de query devolve todas as linhas como um único objeto. Por isso usa-se `foreach` ou atribuição direta, nunca `| ForEach-Object` nem `@(...)`.
  - Foi isto que causou o erro do Refresh ratings: só a primeira coluna era lida.
  - O mesmo defeito impedia o refresh semanal e escolheria a base mais antiga se houvesse várias.
  - Há agora um teste que imita as respostas reais do MariaDB.

### O que foi tentado e abandonado

- **Publicar a 1.5.0.** O CI falhou por causa dos nomes curtos 8.3 no servidor de compilação. Apagar a tag remota foi bloqueado, por isso a correção saiu como 1.5.1 e a tag 1.5.0 ficou sem release.
- **Guardar as escolhas de trailer só na configuração do dashboard do PC (1.5.3).** Foi substituído por uma tabela no servidor na 1.5.4, porque as TVs também precisavam de escolher e de ler as escolhas. As escolhas antigas são migradas automaticamente.
- **Média dos ratings.** Ficou de fora, pela confusão que criaria no Kodi.
- **Nome de demonstração com acentos nos dados de demo.** Aparecia corrompido (ficheiro sem BOM lido pelo PowerShell 5.1) e foi trocado por um nome só com ASCII.
- **Partilha com a comunidade.** Foi discutida, mas o utilizador preferiu deixar para mais tarde.

### O que ficou por fazer

- **Validar na TV e no PC reais.** Nenhuma das versões 1.5.x foi verificada no hardware real; só nos testes automáticos e no modo demo. Em particular, falta confirmar:
  - o arranque do Kodi sem rede (1.5.8);
  - o Refresh ratings com o rating IMDb no Kodi (1.5.10);
  - a marca "Playing" na biblioteca do PC (1.5.11), que depende de o título enviado pela TV coincidir com o da biblioteca.
- **Kodi 22.** Quando sair a versão final, acrescentar o número da nova base de dados ao add-on e à lista de esquemas aceites pelo refresh de ratings antes de atualizar as TVs. Até lá, convém desligar a atualização automática do Kodi na Play Store.
