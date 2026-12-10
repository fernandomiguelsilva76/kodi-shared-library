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

## Sessão de 2 a 4 de dezembro de 2026 (versões 1.5.12 a 1.5.58)

### O que foi pedido

1. Escrever esta história (`docs/HISTORIA.md`) e o `CLAUDE.md` para quem continuar o projeto.
2. O dashboard do PC estava às vezes em baixo quando o utilizador se ligava ao PC: perceber se crashava. Depois, pô-lo a arrancar com o Windows.
3. A 1.5.12 não aparecia na página de releases do GitHub.
4. "Select first unwatched" nas séries não funcionava em nenhuma TV, com a opção em "Always" e o skin Estuary.
5. "Most watched genres" vazio nas estatísticas do PC.
6. Um aviso de versão nova no dashboard, com forma de atualizar, como no Inbox Focus.
7. Saber se os `.md` estavam a ser atualizados com as conversas e decisões. Decisão: a `HISTORIA.md` passa a ser atualizada sempre, a cada alteração ou decisão, sem ser preciso pedir (regra escrita no topo do `CLAUDE.md`).
8. Depois da 1.5.21: as estatísticas mostravam vistos, mas horas a 0, géneros vazios e 10 vistos por TV contra 7 nos totais.
9. Um botão para verificar à mão se há versão nova (até aí, só clicando na versão no fundo da página, que ninguém descobre).
10. O Kodi arrancou sem rede (add-on 1.5.18), mostrou "Web server failed to start" e o add-on propôs fechar o Kodi quase logo, sem esperar os 2 minutos. Pedido: um mecanismo de retry, ou algo melhor.
11. Com a 1.5.24 "não funcionou": "Web server failed to start" mal o Kodi arranca, add-on 1.5.24, "Wait for network" a 30, três arranques.
12. Três pedidos de uma vez (4 de dezembro):
    - no dashboard, em TMDB and ratings, um botão para fazer o refresh dos ratings à mão e a data do último;
    - no instalador, as pastas partilhadas eram um campo e um "segundo campo opcional": pouco prático e fixo ("e se fossem 3 ou 1000?");
    - no fim do instalador, a caixa "Open the dashboard" por marcar deixava a app parada. O utilizador quer que esteja sempre a correr e que, ao recarregar o browser (ou sozinho), já mostre a versão nova.
13. A 1.5.26 "funcionou". Novo pedido: Downloads aparece sempre vazio do lado do Radarr. O utilizador usa o Radarr assim: um filme só lá está enquanto não é descarregado, e é retirado depois do download. Pediu uma opção para esses filmes aparecerem, ou que se validasse se a forma de os ir buscar estava errada.
14. Com a 1.5.27 a lista mostrou os 4 filmes do Radarr, mas o Clayface aparecia duas vezes: em "Waiting for download" (From 2026-12-08) e em "Coming soon".
15. Um pequeno poster ao lado de cada filme ou série nas listas de Downloads.
16. (Escrito por engano na sessão do Inbox Focus e passado para aqui.) Fanart nas estatísticas, e verificar se faz falta noutros sítios; um símbolo ao lado das TVs (por exemplo uma TV), em todo o lado onde aparecem; o History por tipo e com filtro; as Settings visualmente mais impactantes; e rever a página toda para ficar mais profissional e com mais impacto.
17. No fim da instalação é sempre preciso carregar em Enter na janela do PowerShell. Pedido: fechar sozinha quando corre bem, e com erro também, se o erro aparecer numa mensagem.
18. Um poster também na lista "Latest removals" das salvaguardas.
19. Ao instalar uma versão nova a partir do dashboard, o instalador ficava escondido na barra de tarefas. Pedido: mostrá-lo à frente.
20. Com a 1.5.30 instalada, o aviso da 1.5.32 só mostrava as notas da 1.5.32. Pedido: mostrar também as da 1.5.31 (todas as versões que faltam).
21. "Watching now" e o "Playing" de cada TV apareciam sem fanart.
22. O aviso da 1.5.35 mostrava "See the release page." em vez das notas.
23. O problema do foco ao abrir uma série: com a biblioteca local nunca aconteceu, e nas primeiras versões do add-on, já com a biblioteca no PC, também não. O que mudou, e o que se pode melhorar? Pedido: não mudar nada sem confirmar. Depois de confirmar: medir primeiro.
24. Com a TV no add-on 1.5.37, o cartão "Opening speed" dizia que não havia nada medido.
25. Só chegavam medições da KODI SALA. A KODI PAIS (também no add-on 1.5.37) continuava sem enviar nada, mesmo depois de abrir séries e de reiniciar o Kodi.
26. O utilizador descobriu que as medições só chegavam com o Kodi aberto mais de 5 minutos. Pediu que fossem enviadas também ao fechar o Kodi.
27. Perguntou se os ajudantes de diagnóstico pesam na performance. Decidido: o ajudante volta a olhar só a cada 0,3 s, também durante o "Loading".
28. Com a encriptação do MariaDB desligada à mão, o utilizador confirmou na TV que o "Loading" desapareceu e o cursor ficou no episódio certo. Pediu que ficasse no setup.
29. Pediu para tirar já a medição (o cartão "Opening speed" não se fechava e já não era preciso).
30. Com a opção "Select the first unwatched..." do add-on desligada, o utilizador viu que o Kodi sozinho já funciona bem (o add-on, com a opção desligada, não mexe em nada). E pediu que a notificação de algo novo na biblioteca fosse mais rápida a sair, ou configurável.
31. Esclareceu: a notificação fica tempo demais no ecrã e incomoda (eu tinha percebido "aparecer mais depressa" e fiz a 1.5.43, que o utilizador aceita mas não resolve o pedido).
32. Perguntou se faz sentido atualizar sempre o setup do PC quando não tem alterações, só para a versão bater certo. Concordou com a proposta: setup só quando há alterações para o PC.
33. Pediu sugestões de funcionalidades e melhorias. Da lista escolheu: o ajudante do primeiro episódio a descansar quando a opção está desligada, um buffer de vídeo maior nas TVs, "Up next" no dashboard (e no telemóvel), previsão de quando o disco enche e um resumo dos últimos 7 dias. Recusou o backup fora do PC (copia ele próprio) e as legendas com Bazarr (já tem legendas no Kodi). A revisão do aspeto do dashboard fica para depois destas.
34. Pediu a revisão do aspeto (proposta 8). Percorri todos os ecrãs na demo, no PC e no telemóvel, e mostrei capturas de antes e depois. Pediu que publicasse e que fizesse também a vista de posters da Library.
35. Contou que, quando há uma versão nova do add-on e abre o Kodi, de vez em quando aparece um erro do servidor, porque o Kodi está a atualizar o add-on ao mesmo tempo.
36. Achou que o dashboard obrigava a fazer muito scroll e pediu que fosse organizado por grupos. Depois mostrou a barra do topo e disse que também não a achava bonita.
37. Com a 1.5.49 instalada, mostrou o ecrã largo do PC: muito espaço vazio dos lados (a página tinha largura máxima e ficava ao centro), o que obrigava a fazer scroll, e o cabeçalho parecia pequeno.
38. Sugeriu que a página Downloads tivesse histórico.
39. Com a 1.5.51 instalada, disse que o histórico de downloads não mostrava filmes.
40. Com a 1.5.52, mostrou o cartão com o filtro Movies e "Last year": nenhum filme e nenhum erro (os episódios apareciam: 52 descarregados).
41. A 1.5.53 mostrou "Radarr's history: 0 events". Disse que tinha descarregado um filme nesse dia e lembrou que apaga cada filme do Radarr depois do download, o que já tinha dito antes. Queixou-se, com razão, de perder tempo: devia ter partido disso logo na 1.5.51.
42. Com a 1.5.54, os filmes apareceram, mas faltava o filme desse dia e os posters dos filmes já apagados. Pediu também que desse para ordenar.
43. Perguntou se não dava para ir buscar os posters que faltavam.
44. Com a 1.5.57 os posters apareceram (incluindo o filme do dia, ainda fora da biblioteca). Pediu que, quando um filme já não está na biblioteca, se visse no histórico se ficou marcado como visto e se dissesse isso.
45. Pedido vindo da sessão de diagnóstico das TVs: a TV da sala passou a Wi-Fi (as portas USB avariaram) e os filmes 4K param. Pedia uma opção de read factor no add-on e a limpeza do bloco <cache> antigo do advancedsettings.xml. Não foi feito: a causa é outra (ver decisões).
46. Sugestão do utilizador: na escolha do buffer do add-on, um modo automático em que o add-on calcula o melhor valor e o mostra. Feito na 1.5.59, com a medição da rede, para que um problema como o da sala apareça sem log de debug.
47. Pediu uma revisão do add-on: umas coisas estão no ecrã principal, outras nas definições, e a ordem é confusa. Feito na 1.5.60.
48. Perguntou onde aparecia no PC o resultado do buffer e da rede: não aparecia nada (a TV da sala já tinha a 1.5.60). Pediu uma coluna própria e que a informação seja enviada também quando o Kodi fecha, como noutros casos. Feito na 1.5.61.
49. Nas definições do add-on o foco ficava no nome da TV e as setas do comando mexiam no cursor do nome. Sugeriu que o nome não tivesse o foco e só se editasse com OK. Feito na 1.5.62.

### O que foi feito, por versão

| Versão | O quê |
|---|---|
| Setup 1.5.12 | Os dashboards já não param quando um pedido falha (falha de rede, ligação cortada): só param depois de 20 falhas seguidas. A página faz ping de 5 em 5 minutos, mesmo num separador em segundo plano. Arranques, paragens e o motivo ficam em `dashboard.log`. A versão do telemóvel é reposta de 5 em 5 minutos se parar. |
| Setup 1.5.13 | O dashboard do PC arranca com o Windows (tarefa agendada no logon do utilizador, elevada, modo "sempre ligado", sem botão Stop) e é reposto de 5 em 5 minutos se parar. |
| Add-on 1.5.14 / 1.5.15 | Verificação "Check "Select first unwatched"" em This TV: mostra a opção do Kodi, o que devia ser escolhido e o que foi escolhido. Na 1.5.15 corrige a leitura das temporadas e segue as séries com uma só temporada. |
| Add-on 1.5.16 / 1.5.17 | Um helper no serviço do add-on move o cursor para o primeiro episódio por ver quando o Kodi o deixa no topo; pode ser desligado nas definições. A verificação passa a carregar em OK na série, como o utilizador faz com o comando. |
| Add-on 1.5.18 | Correção real: o Kodi escolhia o episódio certo mas deixava o foco num controlo escondido, sem nenhuma linha destacada. O helper devolve o foco à lista. Confirmado na TV pelo utilizador. |
| Setup 1.5.19 | "Most watched genres" passa a usar a tabela de géneros do Kodi e a contar também as séries. Não resolveu: a causa era outra (ver abaixo). |
| Setup 1.5.20 | Aviso de versão nova no dashboard do PC: botão "New version" com o que muda e "Install now", que descarrega o instalador das releases do projeto e o abre. Clicar na versão no fundo da página verifica na hora. |
| 1.5.21 (add-on e setup) | As estatísticas do que foi visto (vistos por mês, horas, géneros) passam a vir do histórico. O trigger de "visto" guarda também o género e a duração no momento em que se vê. |
| Setup 1.5.22 | Depois de instalar a 1.5.21, o utilizador viu 2 filmes e 5 episódios vistos, mas 10 em "Watched per TV": essa contagem incluía trailers do YouTube. Passou a usar o mesmo filtro. Géneros e horas vazios passam a explicar que são gravados a partir do add-on 1.5.21. |
| Setup 1.5.23 | Botão "Check for updates" no topo, ao lado de Refresh (primeiro foi posto em Settings, mas o utilizador preferiu no topo, junto ao botão "New version"). A dica do botão mostra a versão instalada e a última verificação. |
| Add-on 1.5.24 | O add-on liga a opção do próprio Kodi "Wait for network" (30 segundos) em cada TV que usa a biblioteca partilhada, e a mensagem "Close Kodi" passa a explicar que a rede chegou depois do Kodi. Pode ser desligado nas definições do add-on (General). |
| Add-on 1.5.25 | A mensagem "Close Kodi" deixa de prometer que não volta a acontecer e diz como evitar: abrir o Kodi depois de a TV mostrar que tem rede, ou manter a rede ligada em standby (ou usar cabo). |
| Setup 1.5.26 | Settings > TMDB and ratings: botão "Refresh ratings now" e linha com o último refresh (data e resultado) e a data aproximada do próximo automático. Instalador: lista de pastas partilhadas com Add / Remove, quantas forem precisas. No fim da instalação o dashboard é reiniciado com a versão nova e o instalador confirma que responde; a caixa do fim só abre a página. Uma página do dashboard que esteja aberta recarrega-se sozinha quando a versão muda ou quando o dashboard volta depois de parar. |
| Setup 1.5.27 | Downloads, lado do Radarr: nova lista "Waiting for download" com os filmes monitorizados sem ficheiro que não estão a descarregar (o "Wanted > Missing" do Radarr). Os já lançados aparecem primeiro, com "Searching"; os por lançar mostram a data. |
| Setup 1.5.28 | Um filme por lançar que já está em "Coming soon" (próximos 30 dias) deixa de aparecer também em "Waiting for download". Os por lançar mais longe continuam na lista, com a data. |
| Setup 1.5.29 | Downloads: um pequeno poster ao lado de cada filme (Radarr) ou série (Sonarr) em todas as listas, com a primeira letra quando não há imagem. |
| Setup 1.5.30 | Nova apresentação do dashboard. Cada secção tem um ícone de cor; os cartões de números têm ícone e uma faixa de cor. Statistics abre com um banner com o fanart do filme que espera há mais tempo (clicar abre o detalhe), e "Waiting longest to be watched" tem posters e abre o detalhe. Um símbolo de TV antes do nome de cada TV em todo o lado (a ver agora, TVs, tarefas, remoções, histórico, estatísticas, biblioteca, aviso do restauro), e um de PC para o que foi feito no PC. History: ícone por tipo de evento, tipo de media (filme, série, episódio) por baixo do título, e filtros por tipo e por onde aconteceu. Settings: um painel por serviço (Radarr, Sonarr, TMDB, telemóvel, pastas), com ícone e estado ("Connected", "Key saved", "On"). Em telemóvel o botão "New version" fica só com o ícone, para a barra de cima não sair do ecrã. |
| Setup 1.5.31 | A janela do PowerShell da instalação fecha sozinha. Se houver erro, o instalador mostra-o numa mensagem; se houver avisos (por exemplo uma pasta que não existe), mostra-os numa mensagem informativa. Tudo o que aparece na janela fica também em `setup.log`, na pasta só de administradores. |
| Setup 1.5.32 | Posters em "Latest removals" (Safeguards) e nos eventos da biblioteca do History (adicionado, removido, bloqueado, visto). Como o Kodi apaga a arte de um título quando o título é removido, o PC guarda uma cópia dos endereços dos posters (tabela `art_cache`, schema 8). Só aparece poster nos títulos que já estavam na biblioteca depois desta versão; os removidos antes ficam com a letra inicial. |
| Setup 1.5.33 | "Install" no aviso de versão nova põe a janela do instalador à frente do browser, em vez de ficar só a piscar na barra de tarefas. |
| Setup 1.5.34 | O aviso de versão nova mostra as notas de todas as versões desde a instalada (a mais recente primeiro, com a data de cada uma), e não só as da última. |
| Setup 1.5.35 | "Watching now": cada TV a ver algo aparece numa faixa com o fanart e o poster do título, a TV, o estado e o progresso; clicar abre o detalhe. Na lista das TVs, o "Playing" tem um poster pequeno (também abre o detalhe). |
| Setup 1.5.36 | As notas de cada versão passam a ser publicadas junto com a release, e o dashboard volta a ver em 2 minutos uma release que ainda não tem notas (em vez de 30). |
| Add-on e setup 1.5.37 | Medição, sem mudar comportamento. Cada TV regista quanto tempo cada lista da biblioteca demora a abrir (o tempo do "Loading") e se o foco teve de ser devolvido, e envia isso ao PC (tabela `open_times`, 30 dias). O MariaDB regista durante 24 horas as consultas com mais de 0,5 s (`mysql.slow_log`), e repõe depois as definições que tinha. Novo cartão "Opening speed" na secção TVs, com os tempos por TV, as últimas listas abertas e as consultas mais lentas (de que TV ou do PC), e um botão para gravar mais 24 horas. |
| Setup 1.5.38 | O cartão "Opening speed" passa a atualizar-se a cada minuto e com o botão Refresh (só era lido quando a página abria). O registo de consultas lentas só mexe nas definições do MariaDB quando estão diferentes. |
| Add-on e setup 1.5.39 | O add-on diz ao PC o que está a fazer em cada TV e os últimos problemas que encontrou (aparece na tabela das TVs, por baixo da versão do add-on). Um problema num dos passos do serviço já não impede os outros, e as medições são enviadas primeiro. Novas colunas `addon_status` e `status_at` na tabela `clients`. |
| Add-on 1.5.40 | As medições que ainda estão em memória são enviadas quando o Kodi fecha (ligação com 3 segundos de limite, porque o Kodi dá poucos segundos aos serviços para pararem); a lista que estava aberta também conta. O ajudante deixa de olhar 10 vezes por segundo durante o "Loading" (fica sempre a cada 0,3 s). |
| Setup 1.5.41 | O setup desliga a encriptação do MariaDB (`skip-ssl` no my.ini, com cópia e reversão automática se o login falhar) e os ficheiros de ligação do PC passam a dizer `skip-ssl`. Resolve o "Loading" e a perda de foco ao abrir uma série. |
| Add-on e setup 1.5.42 | A medição sai: o add-on deixa de medir e enviar os tempos das listas, o cartão "Opening speed" e o botão de gravar consultas lentas saem do dashboard, e a tabela `open_times` é apagada (com a permissão da conta das TVs). Fica a linha de estado das TVs ("OK" ou "Problems", e quando o ajudante olhou pela última vez) e a devolução do foco pelo add-on. O agente continua a repor o registo de consultas lentas se ainda estiver ligado. |
| Add-on 1.5.43 | Os títulos novos são anunciados mais depressa: o add-on procura-os a cada minuto, com uma ligação curta só para isso, em vez de só no contacto de 5 em 5 minutos. Configurável em Settings > General, "Look for new titles every" (1, 2 ou 5 minutos). |
| Add-on 1.5.44 | A notificação de títulos novos fica 5 segundos no ecrã (eram 10 a 12) e a duração é configurável em Settings > General, "Show the notification for" (3, 5, 8 ou 12 segundos). |
| Add-on 1.5.62 | Em Settings > General, o nome da TV passa a só de leitura e há uma linha nova por baixo, "Change the name of this TV", que com OK abre o teclado com o nome atual; deixar vazio pergunta se se usa o nome do Kodi. Ao abrir as definições o foco fica nessa linha, e as setas já não mexem no nome. Só para as TVs (sem setup novo). |
| Add-on e setup 1.5.61 | **Correção:** a medição não corria nas TVs que já tinham o add-on, porque o Kodi guarda a escolha antiga do buffer (128 MB, a predefinição até à 1.5.58) e a nova predefinição (Automatic) não lhes chegava; e só corria no modo Automatic. Agora essas TVs passam uma vez para Automatic (só quem estava na predefinição antiga, 128 MB nunca mudado), a rede é medida em qualquer modo (o buffer só muda no Automatic) e a primeira medição é um minuto depois de o Kodi arrancar. O resultado é enviado ao PC logo a seguir a cada medição e quando o Kodi fecha, sem esperar pela verificação dos 5 minutos. **PC:** nova coluna "Network" na lista de TVs: OK, Tight ou Too slow (verde, amarelo, vermelho), a velocidade de leitura, o que o filme mais pesado pede e o buffer (auto ou fixed); a hora da medição aparece ao passar o rato. |
| Add-on 1.5.60 | Ecrãs e definições do add-on reorganizados. **Ecrã principal:** Library, History, TVs, Library updates, Backups, Safeguards, This TV (o uso diário primeiro, depois o que é comum a todas as TVs, por fim esta TV). As TVs, que apareciam uma por linha a meio da lista, passam a uma linha "TVs" com o resumo (quantas, quantas ligadas, o que está a passar e em que TV, versão do Kodi diferente a vermelho), que abre a lista com os detalhes de cada uma. **This TV:** Settings primeiro, depois as verificações (a nova "Check the video buffer and network", com o último resultado, e "Check Select first unwatched"), depois Set up again, Restore saved watched state e Switch this TV back to the local library. **Definições:** General (nome da TV, notificações, esperar pela rede), Playback (buffer de vídeo, a sua verificação e o primeiro episódio por ver) e Library updates por último. As opções guardadas mantêm-se (os ids não mudaram). |
| Add-on 1.5.59 | "Video buffer" tem uma opção nova, **Automatic**, que passa a ser a escolha por omissão (quem nunca mudou a opção fica nela; quem escolheu um valor mantém-no). O add-on vê a memória da TV, procura o filme mais pesado da biblioteca (débito = tamanho ÷ duração, entre os 8 de maior resolução) e lê até 64 MB dele (ou 8 s) pela partilha, pela mesma camada de ficheiros do Kodi. O buffer fica em 256 MB nas TVs com 2 GB ou mais (128 MB quando a rede lê 3 vezes mais depressa do que o filme pede), 128 MB com 1 a 2 GB, 64 MB abaixo disso. O resultado aparece nas definições ("Last check"), com "Check now" para medir na hora, e na lista de TVs do dashboard do PC; se a TV lê mais devagar do que o filme mais pesado pede, aparece como problema (vermelho) e a TV avisa uma vez. Mede alguns minutos depois de o Kodi arrancar e depois uma vez por dia, nunca durante um vídeo. Só para as TVs (sem setup novo). |
| Setup 1.5.58 | No histórico de downloads, um filme que já saiu da biblioteca e que o histórico regista como visto mostra "watched AAAA-MM-DD, no longer in the library" (a data é a última vez que foi visto, de kodi_shared.activity). |
| Setup 1.5.57 | No histórico de downloads, os filmes que continuam sem poster (apagados antes de a cache de posters os ver, ou ainda fora da biblioteca) são procurados no TMDB pelo título e ano, com a chave TMDB já configurada no dashboard; no máximo 15 de cada vez, para a página não demorar. O poster encontrado fica em art_cache, por isso cada filme só é procurado uma vez (o servidor do telemóvel procura mas não grava). Sem chave TMDB, nada muda. |
| Setup 1.5.56 | Histórico de downloads: (1) aparecem também os filmes novos nas pastas da biblioteca que o Kodi ainda não adicionou ("not in the library yet": nenhuma TV fez a atualização da biblioteca desde o download), com qualidade pelo nome do ficheiro e tamanho; (2) os filmes que já saíram da biblioteca usam o poster guardado em art_cache, que o dashboard atualiza antes de montar o histórico; (3) clicar no cabeçalho de uma coluna (When, Title, Quality, Size, Result) ordena por ela, e um segundo clique inverte. A tag v1.5.55 ficou sem release: o teste novo falhou no CI porque a pasta temporária do GitHub tem um nome curto (8.3); o teste passou a usar uma pasta dentro do repositório. |
| Setup 1.5.54 | Os filmes do histórico de downloads passam a vir do nosso registo do que entra na biblioteca (kodi_shared.activity, escrito pelas TVs quando o Kodi adiciona um título), e não do Radarr. Enquanto o filme ainda está na biblioteca, mostram-se o poster, a qualidade (pela resolução do vídeo) e o tamanho do ficheiro; depois aparece "no longer in the library". Ao Radarr só se pedem os downloads falhados. Os episódios continuam a vir do Sonarr. Sai a linha de diagnóstico da 1.5.53. |
| Setup 1.5.53 | O histórico de downloads pede ao Radarr um tipo de evento de cada vez (importados, falhados e "grabbed" para o tamanho), para que renomeações, apagados e outros eventos não encham a página. Quando não aparece nenhum filme, uma linha por baixo da tabela diz o que o Radarr respondeu: quantos eventos, de que tipos, o mais recente e quantos caem no período. |
| Setup 1.5.52 | O histórico de downloads passa a pedir ao Radarr as páginas do histórico (as mesmas do ecrã Activity > History dele), sem o filme em cada evento, e junta o título e o poster a partir da lista de filmes. Se o Radarr ou o Sonarr derem erro, fica escrito no registo do dashboard. |
| Setup 1.5.51 | Downloads ganha o cartão "Download history": o que o Radarr e o Sonarr descarregaram para a biblioteca e os downloads que falharam (com o motivo ao passar o rato), com data, poster, episódio, qualidade e tamanho. Período: 7 dias, 30 dias (por omissão), 90 dias ou um ano; filtros All / Movies / TV shows / Failed; no topo, o total descarregado e quantos falharam. Também no telemóvel. |
| Setup 1.5.50 | O dashboard usa a largura toda do ecrã (até 2200 px): o menu fica encostado à esquerda e os cartões ocupam o resto. Em ecrãs largos (1400 px ou mais), "Continue watching" e "Up next" ficam lado a lado (o primeiro só com a largura dos seus posters, até metade); se só um existir, ocupa a linha toda. O cabeçalho fica maior (logótipo, nome e botões); no telemóvel cresce um pouco. |
| Setup 1.5.49 | O dashboard deixa de ser uma página comprida: o menu da esquerda (no telemóvel, a barra de cima) mostra um grupo de cada vez. Grupos: Home, Library, Statistics, Downloads, Cleanup & files (limpeza e saúde dos ficheiros), TVs (TVs, atualizações da biblioteca e proteções), Backups, History e Settings. O endereço guarda o grupo (#library, #stats...), por isso atualizar a página ou um link abre o mesmo grupo, e os nomes antigos das secções continuam a funcionar. A barra do topo fica mais simples: logótipo, nome, botão "New version" discreto (só quando há versão nova), botão de atualizar com a hora da última atualização, e um menu "⋯" com "Check for updates" e "Stop the dashboard". |
| Add-on 1.5.48 | Enquanto o Kodi para o serviço (ao fechar, ou para instalar uma versão nova do add-on, muitas vezes logo a seguir a arrancar), o add-on já não mostra "The shared library server cannot be reached" nem "No connection to the shared library server", não oferece a biblioteca local e não envia problemas ao PC: a ligação cortada nesse momento não é um problema do servidor. Só para as TVs (sem setup novo). |
| Setup 1.5.47 | Aspeto do dashboard. "Continue watching" e "Up next" passam de tabelas a filas de posters (com o episódio no canto, barra de progresso e tempo que falta; no telemóvel desliza-se para o lado). A Library ganha a vista "Posters" (por omissão, a escolha fica guardada no browser) ao lado da lista, com os mesmos filtros e ordenação e marcas New / Watched / Playing. Em Statistics sai o cartão "Waiting to be watched", que repetia o banner. Os nomes das TVs já não partem em duas linhas. No telemóvel, o último cartão do topo ocupa a linha toda e a Library mostra 3 posters por linha. Os posters destas vistas são pedidos ao TMDB em 185 px (eram 92). |
| Add-on e setup 1.5.46 | **TVs:** com a opção "Select the first unwatched..." desligada, o ajudante só verifica de 10 em 10 segundos se foi ligada (antes, 3 vezes por segundo), e a linha de estado no PC diz "first unwatched option off". Nova definição "Video buffer" (General): a memória com que o Kodi lê o vídeo à frente passa dos 20 MB do Kodi para 128 MB (opções: o valor do Kodi, 64, 128 ou 256 MB). **PC:** cartão "Up next" na página inicial (também no telemóvel): o próximo episódio na biblioteca de cada série vista nos últimos 60 dias. Em Statistics, "Last 7 days" (adicionados, vistos com horas e a série mais vista, removidos, variação do espaço livre) e "Disk space" por disco, com a previsão de quando enche. Tabela nova `kodi_shared.disk_space`, preenchida pelo agente. |
| Setup 1.5.45 | O aviso de versão nova do dashboard só considera releases com setup do PC. O CI só junta o setup a uma release do add-on quando mudou algo que o setup instala desde a release anterior (`pc/`, `installer/`, o repositório Kodi, o logótipo); uma tag feita à mão (alterações do PC) tem sempre setup. |

### Decisões técnicas e porquê

**Dashboard sempre disponível**
- **A causa das paragens.** Não havia crash. Uma cópia aberta à mão parava 1 hora depois de a última página fechar, e um único pedido falhado podia terminar o servidor. Os registos em `dashboard.log` servem para confirmar o motivo da próxima vez.
- **Tarefa no logon, não como SYSTEM.** O dashboard do PC precisa do browser e da Reciclagem do utilizador, por isso corre como o utilizador que instalou, com privilégios elevados. O gatilho de 5 em 5 minutos com "IgnoreNew" repõe-no se parar, sem abrir duas cópias.

**Releases que não apareciam no GitHub**
- Era um incidente do próprio GitHub: as ligações diretas para a release funcionavam. Não houve alteração.

**"Select first unwatched"**
- **A regra do Kodi foi replicada** (`diagnose.first_unwatched`), para a verificação e o helper decidirem como o Kodi decidiria: só a contagem de vezes visto, sem especiais nem "All seasons" a menos que a opção do Kodi os inclua.
- **O helper só mexe quando o cursor ficou no topo**, para nunca desfazer uma escolha do Kodi ou do utilizador.
- **A correção que resolveu foi o foco, não a seleção.** O helper espera que o diálogo "Loading" feche e, se o foco estiver num controlo escondido, devolve-o à vista visível do Estuary (ids 50 a 55 e 500 a 502).

**Estatísticas**
- **Porquê estava tudo a zero.** Três consultas à base de dados do PC mostraram:
  - a biblioteca não tinha nenhum filme nem episódio marcado como visto, apesar de o histórico registar vários;
  - cada título visto é removido entre 1 e 60 minutos depois (tabela de remoções), e o visto vai com ele.
  - O utilizador confirmou que apagar o que já foi visto é intencional.
- **O histórico passa a ser a fonte.** Vistos por mês, horas e géneros vêm de `kodi_shared.activity`. A biblioteca só conta para o que foi visto antes do primeiro registo do histórico, para não contar duas vezes.
- **Género e duração gravados no momento.** Depois de apagado o título já não há como os saber. O trigger novo (v3) chama o procedimento `log_watched`, que guarda o género do filme (ou da série, nos episódios) e a duração. Os trailers tocados pelo YouTube deixaram de ser registados como episódios vistos.
- **Convivência com TVs desatualizadas.** O marcador do trigger v3 inclui também o da versão anterior, para que uma TV com o add-on antigo não o substitua; e o add-on só cria o v3 se o PC já tiver o procedimento novo.

**Aviso de versão nova**
- **Leitura pública, sem dados enviados.** O dashboard lê a última release do repositório público no GitHub, no máximo de 30 em 30 minutos.
- **Instalador sempre do mesmo sítio.** O ficheiro é descarregado do endereço fixo das releases do projeto, nunca de um endereço vindo da resposta. Só o dashboard do PC pode instalar; a versão do telemóvel nem mostra o aviso.
- **Notas.** Nas releases só do PC (tag criada à mão), as notas passam a ser escritas depois da compilação, porque é o que o aviso mostra.

**Kodi sem rede no arranque (1.5.24)**
- **Porque não esperou.** A espera de 2 minutos é pela rede. A pergunta "Close Kodi" só aparece quando o servidor já responde; neste caso a rede voltou segundos depois de o Kodi arrancar, tarde demais para ele.
- **Não há retry possível dentro do Kodi.** Confirmado no código do Kodi 21: quando a base falha no arranque, o `CDatabaseManager` marca-a como falhada e não volta a tentar até o Kodi ser aberto de novo. Recarregar o mesmo perfil não reabre as bases (`LoadProfile` sai logo quando o perfil já está ativo).
- **A solução é evitar o problema.** A opção "Wait for network" do Kodi (`powermanagement.waitfornetwork`, 0 a 30 segundos, 0 por omissão) faz o Kodi esperar por uma ligação de rede **antes** de abrir as bases de dados. O add-on põe-na a 30 segundos.
  - **Sem atraso com rede.** O Kodi verifica logo à primeira e depois de 200 em 200 ms, e avança assim que há ligação: os 30 segundos são só o máximo (pergunta do utilizador).
  - **Limite:** só espera até haver uma ligação de rede, não até o servidor responder. Se a rede demorar mais de 30 segundos, o aviso "Close Kodi" continua lá como recurso.
  - **Na primeira vez** a opção só vale a partir do arranque seguinte, porque o Kodi já arrancou quando o add-on a liga.
- **Não funcionou nas TVs (confirmado no código do Kodi para Android).** O Kodi lê a lista de redes do Android uma única vez, ao arrancar. Se a TV ainda não tem nenhuma rede nesse instante, a lista fica vazia e o "Wait for network" é saltado logo (`if (!IsAvailable()) return;`); a rede que chega depois nunca entra nessa lista. Só ajuda quando a rede já é conhecida mas ainda não está ligada. Ficou ligado porque não faz mal, mas a mensagem da 1.5.24 prometia demais e foi corrigida na 1.5.25.
- **O que resta.** O add-on só arranca depois de o Kodi abrir as bases, por isso não pode evitar isto. As soluções são do lado da TV: abrir o Kodi depois de a rede estar ligada, manter a rede ligada em standby, ou usar cabo. O aviso "Close Kodi" fica como recurso.
- **"Web server failed to start"** é uma mensagem do próprio Kodi (o servidor web interno, usado por comandos no telemóvel) quando arranca sem rede. O add-on não depende dele.

**Instalador e dashboard depois de uma atualização (1.5.26)**
- **Porque a app não arrancava.** O instalador já reiniciava a tarefa do dashboard, mas logo a seguir a matar o processo a tarefa ainda aparecia como "a correr" e, com "IgnoreNew", o arranque era ignorado sem erro. O dashboard só voltava com o gatilho de 5 em 5 minutos. Agora o instalador pára a tarefa, espera que deixe de estar a correr, arranca-a e espera até 30 segundos que responda em `/api/ping`, dizendo a versão que ficou a correr.
- **A caixa do fim** ficou, por marcar, só para abrir o browser ("it is already running").
- **Página aberta recarrega sozinha.** `/api/ping` devolve a versão; a página guarda a versão com que foi servida e recarrega quando difere (verificação a cada minuto) ou quando o dashboard volta depois de ter estado parado (a cada 10 segundos enquanto está parado). Uma ação que receba 403 (token antigo depois do reinício) também recarrega.
- **Pastas partilhadas.** Lista com Add / Remove em vez de dois campos fixos. É lembrada como uma só lista separada por `;` (o script de instalação já aceitava qualquer número); a primeira vez lê os dois valores antigos ou as pastas guardadas no `dashboard.json`. Barra final é retirada de cada pasta, porque `G:\"` fecharia mal as aspas na linha de comando.
**Downloads do Radarr vazios (1.5.27)**
- **A forma de ir buscar estava certa, mas incompleta.** "Coming soon" é o calendário do Radarr (datas de lançamento nos próximos 30 dias) e "Downloading now" é a fila de downloads ativos. Um filme já lançado que o Radarr ainda está a procurar não está em nenhum dos dois, e é exatamente o caso de uso do utilizador.
- **Lista sempre visível em vez de uma opção.** Os filmes monitorizados sem ficheiro (`/api/v3/movie`, `monitored` e sem `hasFile`), tirando os que estão na fila, servem qualquer forma de usar o Radarr, por isso não ficou como definição. Máximo de 100, lançados primeiro e depois por data em que foram acrescentados.
- **Sem repetir (1.5.28).** Um filme por lançar com data nos próximos 30 dias já está em "Coming soon"; só aparece numa das listas. Os por lançar com data mais distante ficam em "Waiting for download", senão não apareciam em lado nenhum.
- **Posters (1.5.29).** Vêm do endereço público que o Radarr/Sonarr guardaram (TMDB, TheTVDB), nunca do `/MediaCover` deles, que pede a chave da API e a poria na página. Os do TMDB são pedidos no tamanho pequeno (w92). Nos episódios é o poster da série. Só endereços `https://`.
- **Só Radarr.** No Sonarr a lista de episódios em falta pode ser enorme e não foi pedida.

- **Próximo refresh de ratings** é uma estimativa: último refresh + 7 dias; o agente do PC verifica de 15 em 15 minutos.

**Nova apresentação (1.5.30)**
- **Onde pôr fanart.** Na página só a Statistics tinha espaço para isso: o banner usa o fanart do filme que espera há mais tempo, que já é destaque nos números. As outras listas (Continue watching, Library, Downloads, Cleanup) já têm ou ganharam posters, e o detalhe de cada título já abre com o fanart. Os posters e o fanart do banner vêm do que o Kodi guardou (`art`), como na Library.
- **Símbolo das TVs.** Um ícone de TV (e um de PC para o que é feito no PC) através de uma só função, `tvLabel`, usada em todos os sítios onde aparece um nome de TV. Na tabela das TVs o ícone fica verde quando a TV está ligada.
- **History.** Já havia os grupos (All, Added, Removed, Watched, System). Juntou-se o ícone de cada tipo de evento e dois filtros na página, por tipo de media e por TV ou PC, aplicados sobre os eventos já carregados (sem pedidos novos ao servidor).
- **Settings.** Os campos e botões são os mesmos (os mesmos ids), por isso nada mudou no servidor. Só mudou a apresentação: painéis com ícone e estado. Os ícones são genéricos (filme, TV, estrela), sem logótipos de terceiros.

**Instalação sem carregar em Enter (1.5.31)**
- O instalador chama o script com `-NoPause` e `-ResultFile` (um ficheiro na pasta temporária do instalador). O script escreve lá o erro e os avisos (`Write-Warn2` passou a guardá-los), e o instalador lê-o e mostra-o numa mensagem: de erro se falhou, informativa se correu bem mas com avisos, e nenhuma se correu tudo bem.
- Como a janela fecha, o texto completo fica em `setup.log` (`Start-Transcript`) na pasta só de administradores, protegida antes de o log começar. Correr o script à mão continua a pedir Enter no fim, para se poder ler.

**Posters dos títulos removidos (1.5.32)**
- **Porquê uma cópia.** Em casa o que é visto é apagado de propósito, e o Kodi apaga a arte (`art`) com o título. No momento em que o dashboard mostra a remoção, o poster já não existe na biblioteca.
- **Como.** `Update-ArtCache` copia para `kodi_shared.art_cache` o endereço do poster e do fanart de cada filme e série, com o título no mesmo formato que as salvaguardas e o histórico registam ("Título (Ano)" nos filmes, o nome nas séries). Corre no agente (de 15 em 15 min) e no dashboard (no máximo de 10 em 10 min). Os episódios usam o poster da série (o título do episódio começa por "Série S01E02"). Entradas sem ver o título há mais de 400 dias são apagadas.
- **Só endereços, não imagens**, como no resto do dashboard; o PC nunca apaga nada da base do Kodi.

**Instalador à frente (1.5.33)**
- O Windows só deixa trazer uma janela para a frente ao programa que o utilizador está a usar. O dashboard corre em segundo plano (tarefa agendada), por isso o instalador que ele abre ficava só a piscar na barra de tarefas.
- `Show-WindowInFront` espera até 20 s pela janela do assistente (corre num processo `KodiSharedLibrary-Setup-x.y.z.tmp`), carrega e larga a tecla Alt (o que levanta esse bloqueio) e põe a janela à frente. Testado neste PC com uma janela aberta por um processo em segundo plano. Se não conseguir, fica registado em `dashboard.log` e o instalador continua a funcionar como antes.

**Notas de todas as versões em falta (1.5.34)**
- O dashboard passou a ler a lista de releases do GitHub (`releases?per_page=30`, o mesmo tipo de pedido, nada é enviado) em vez de só `releases/latest`. Ignora rascunhos, pré-releases e tags fora do formato `x.y.z`, e mostra no máximo 15 versões.
- A versão a instalar continua a ser a mais recente, e o instalador continua a vir do URL fixo das releases.

**Fanart do que cada TV está a ver (1.5.35)**
- As TVs só enviam o texto do que está a passar ("Title (Year)" ou "Show S01E02 - Title"). `Get-Clients` encontra o título na biblioteca no próprio SQL (o filme com esse "Title (Year)", ou a série cujo nome é o início do texto do episódio), sem passar texto nenhum para a consulta, e depois lê o poster e o fanart desse id.
- Episódios usam o poster e o fanart da série. Se o título não estiver na biblioteca, fica a letra inicial e o fundo de cor.

**Notas que faltavam no aviso (1.5.36)**
- Causa: o CI publicava a release sem notas e só depois eram escritas (`gh release edit`). O dashboard do utilizador viu a 1.5.35 nesse intervalo de um minuto e guardou-a em cache 30 minutos, sem notas.
- Agora as notas vão na mensagem da tag anotada (`git tag -a vX.Y.Z -m "..."`), e o CI publica a release já com elas. Por precaução, o dashboard volta a perguntar ao fim de 2 minutos quando a última release não tem notas.

**Foco ao abrir uma série: medir antes de mexer (1.5.37)**
- **O que se sabe.** Com a biblioteca local nunca aconteceu; nas primeiras versões do add-on, já com a biblioteca no PC, também não. Na foto do problema o foco ficava num controlo escondido depois de o "Loading" fechar. O "Loading" só aparece quando a lista demora a chegar, por isso a hipótese é que abrir uma série ficou mais lento algures depois das primeiras versões.
- **Suspeitos (por ordem):** trabalho pesado no PC ao mesmo tempo (agente e dashboard: estatísticas, File health no disco servido por NFS, Cleanup, Radarr/Sonarr, ratings, cópia dos posters); mais dados nas tabelas que o Kodi junta (ratings do IMDb desde a 1.5.10, biblioteca maior); os triggers do histórico (só atuam em escritas); a verificação dos triggers de hora a hora pelo add-on (consulta ao `information_schema`).
- **Como se mede.** O helper da TV vê quando o "Loading" abre e fecha (de 0,1 em 0,1 s enquanto está aberto) e regista um tempo por lista aberta; o serviço envia-os a cada minuto. O registo de consultas lentas usa a tabela `mysql.slow_log` para o dashboard a poder ler; o agente liga-o e desliga-o pela hora em `kodi_shared.meta` (`slowlog_until`) e guarda as definições anteriores em `slowlog_prev`. A primeira instalação da 1.5.37 grava 24 horas sozinha.
- **Limitação.** Uma ligação ao MariaDB guarda o limite que tinha quando abriu, e o Kodi mantém a sua ligação aberta. As consultas de uma TV só entram depois de o Kodi ser reaberto nela.
- **"Nothing measured yet" com dados (1.5.38).** A TV estava a enviar (9 medições na tabela, confirmadas com uma consulta no PC), mas o cartão só era lido ao abrir a página, e a página tinha sido aberta antes de chegarem.
- **Passos do serviço isolados e estado enviado ao PC (1.5.39).** A KODI PAIS não enviava medições e não se sabia porquê: os erros só ficavam no log dessa TV. No serviço, os passos corriam em sequência e um erro num deles (por exemplo os triggers de proteção ou as novidades) saltava todos os seguintes, incluindo o envio das medições. Agora cada passo corre à parte, as medições vão primeiro, e o add-on escreve no PC uma linha de estado ("OK" ou "Problems: ...", mais quando o ajudante olhou pela última vez e quantas listas mediu e enviou).
- **Causa real de a KODI PAIS "não medir" (descoberta pelo utilizador).** As medições ficam em memória e só são enviadas no contacto com o PC, de 5 em 5 minutos. Se o Kodi fecha antes disso, perdem-se. Com o Kodi aberto mais de 5 minutos, a KODI PAIS enviou. Eu devia ter explicado isto logo, em vez de perguntar outra vez como as séries eram abertas (o utilizador abre sempre da mesma maneira em todas as TVs). Resolvido na 1.5.40: as medições são enviadas também ao fechar o Kodi.
- **Peso dos diagnósticos (1.5.40).** O único com algum peso era o ajudante a olhar 10 vezes por segundo durante o "Loading": cada leitura do ecrã a partir do Python bloqueia o ecrã do Kodi por um instante, e isso acontecia justamente enquanto a lista carregava. Voltou aos 0,3 s, com um pouco menos de precisão na medição. O resto (envio das medições e do estado de 5 em 5 minutos, cartão no PC, registo de consultas lentas que se desliga sozinho ao fim de 24 horas) pesa muito pouco. Plano: quando houver medições suficientes das três TVs, retirar a medição toda e manter só a linha de estado das TVs.
- **Primeiros resultados das medições (6 de dezembro, KODI PAIS e KODI SALA, 39 aberturas).** Ao abrir os episódios de uma série pela primeira vez, o "Loading" aparece quase sempre (0,5 a 0,7 s visível) e, nesses casos, o foco perde-se quase sempre e o add-on devolve-o. Quando a lista abre sem "Loading" (já em cache), o foco nunca se perde. Conclusão: o foco perde-se por causa do "Loading" que o Kodi mostra enquanto espera pela base de dados do PC; com a biblioteca local a lista abria depressa demais para o "Loading" aparecer. No registo de consultas lentas (24 horas, já desligado): `season_view` demorou 0,53 s para 40 linhas e `tvshow_view` 0,51 s, ambos vindos de uma TV. Próximo passo: medir essas consultas diretamente no PC para ver se são sempre lentas ou só na primeira vez. Nada foi mudado.
- **Consultas medidas no PC (6 de dezembro).** `season_view` de uma série: 27 ms na primeira vez, 8 ms depois; `tvshow_view`: 9 ms e depois 4 ms. O plano usa os índices. A base de dados não é a demora: os 0,5 s do registo foram um caso isolado (logo a seguir a uma escrita pesada do PC na `art_cache`). O `skip-name-resolve` e o `optimizer_search_depth=1` já estão no my.ini desde a instalação. Hipótese: a demora está no número de idas e voltas entre a TV e o PC (o Kodi faz várias consultas por cada lista, e por cada item), por isso pesa a latência da rede. Próximo passo: medir a latência do PC para cada TV. Nada foi mudado.
- **Latência medida (6 de dezembro).** Todas as TVs estão ligadas por cabo. Ping do PC para a KODI PAIS e a KODI SALA: 0 ms, sem perdas. Não é a rede nem a base de dados. Hipótese seguinte: o Kodi abre uma ligação nova ao MariaDB para cada lista (e o MariaDB 11.4 pode negociar encriptação em cada ligação, o que pesa no processador de uma TV), ou faz muitas consultas por lista. Próximo passo: contar no PC as ligações, as consultas e as ligações encriptadas enquanto se abre uma série numa TV. Nada foi mudado.
- **Ligações contadas (6 de dezembro, KODI SALA, MariaDB 13.1.2).** Ao abrir uma série, a TV abriu 36 ligações ao MariaDB em 30 segundos, todas encriptadas, com 297 consultas; o MariaDB só esteve ocupado 0,56 s no total. A demora é o Kodi abrir uma ligação nova atrás de outra e montar a encriptação em cada uma no processador da TV. O MariaDB encripta por omissão desde a 11.4, o que pode explicar que as primeiras versões, com outro MariaDB, não tivessem o problema (não confirmado). O nosso código (add-on e scripts do PC) não usa encriptação. Proposta, a confirmar com o utilizador: testar primeiro à mão, com a encriptação desligada no MariaDB (`skip-ssl`, com cópia do my.ini para voltar atrás), e só depois pôr no setup. Nada foi mudado.
- **Teste com a encriptação desligada (6 de dezembro, à mão no PC, com cópias `.bak-tls` para voltar atrás).** O utilizador confirmou. Acrescentado `skip-ssl` ao my.ini e aos ficheiros de ligação do PC, MariaDB reiniciado. Medição seguinte na KODI SALA: 67 ligações, 0 encriptadas, 940 consultas em 30 segundos. Tempo total ligado: 17 s, contra 83 s para 36 ligações com encriptação, ou seja, cada ligação passou de cerca de 2,3 s para cerca de 0,25 s. O utilizador confirmou na TV: o "Loading" desapareceu e o cursor fica no episódio certo. **Causa do problema do foco encontrada e resolvida (setup 1.5.41):** a encriptação que o MariaDB faz por omissão em cada ligação. Decisão: sem encriptação na rede de casa (as ligações das TVs, incluindo a palavra-passe da conta do Kodi, passam sem encriptação, como antes do MariaDB 11.4). A devolução do foco pelo add-on fica como rede de segurança. A medição foi retirada na 1.5.42, a pedido do utilizador.
- **Seleção do primeiro episódio por ver sem o add-on (6 de dezembro).** Com a encriptação desligada, o utilizador desligou a opção do add-on e o Kodi sozinho põe o cursor bem. Fica a opção (desligada nessa TV); retirar o ajudante do add-on só se o utilizador pedir.
- **Versões do setup e do add-on deixam de coincidir (1.5.45).** O setup só traz o que corre no PC; o add-on chega às TVs pelo repositório Kodi. Um setup sem alterações só fazia aparecer o aviso no PC sem mudar nada. Decisão do utilizador: setup só quando há alterações para o PC. O número do setup fica atrás do do add-on (por exemplo setup 1.5.45 com add-on 1.5.47), e a tabela das TVs mostra a versão do add-on de cada TV.
- **Nome da TV só com OK (1.5.62).** Nas definições de um add-on, um campo de texto é um controlo de edição: quando tem o foco, as setas esquerda/direita movem o cursor, sem ser preciso OK. Como o Kodi dá o foco ao primeiro controlo, o nome ficava logo a ser editado. As definições antigas do Kodi não permitem um campo que só edita com OK, por isso o nome fica desativado (só se vê) e muda-se por uma ação que abre o teclado.
- **Resultado da rede no PC (1.5.61).** Vai dentro do estado que o add-on já envia (`clients.addon_status`), como um segmento "Network: ..." sem "|", que o dashboard separa para a sua coluna: não foi preciso mudar a base de dados. Um valor guardado nas definições de um add-on mantém-se quando a predefinição muda, por isso uma predefinição nova não chega às TVs já configuradas; a migração única só toca em quem tinha o valor antigo sem nunca o ter mudado (registo do add-on sem `mode`, 128 MB aplicados).
- **Organização do add-on (1.5.60).** Regra seguida: o ecrã principal mostra o estado e leva às ações; as definições só têm opções. Cada opção das definições que tem uma verificação aparece também em This TV, ao lado das outras verificações, e as definições estão agrupadas pelo mesmo tema (General, Playback, Library updates). Não se juntou tudo num só sítio porque as definições do Kodi não mostram estado em tempo real nem listas.
- **Buffer automático (1.5.59).** O tamanho do buffer só ajuda a passar quebras curtas: se a TV lê em média mais devagar do que o filme toca, nenhum tamanho resolve. Por isso o modo automático mede a leitura real (o que apanha Wi-Fi, router e o tamanho de bloco do servidor NFS) e diz quando não chega, em vez de só escolher um número. O read factor e o modo do buffer ficam como estão: o read factor só pesa quando a rede é muito mais rápida do que o filme, e a TV da sala já tinha 10x. A leitura de teste usa `xbmcvfs.File`, que abre o ficheiro sem a cache do Kodi, com o mesmo cliente NFS da reprodução. Com o Automatic, um valor posto à mão no Kodi é substituído quando uma medição nova dá outro tamanho; quem quiser um valor fixo escolhe-o no add-on.
- **Paragens do 4K por Wi-Fi: o servidor NFS serve blocos de 8 KB (sem versão nova).** No log de debug da TV aparece "NFS: chunks: r/w 8192/8192": o servidor NFS do PC só aceita leituras de 8 KB, e o Kodi não pode passar disso (o `nfs.chunksize` de 128 KB é só um máximo do lado do cliente). O libnfs lê um bloco de cada vez e espera pela resposta: por cabo (cerca de 0,3 ms de ida e volta) chega e sobra, mas por Wi-Fi (alguns ms) fica abaixo dos cerca de 3,4 MB/s que o filme pede. Cada paragem vem depois de a cache ser esvaziada por um salto no ficheiro (do comando ou do próprio demuxer no MP4) e dura cerca de 9 s, o tempo de a voltar a encher. Duas leituras erradas do pedido, confirmadas no código do Kodi 21: (1) "SetReadRate - set cache throttle rate" é o débito médio do ficheiro (tamanho ÷ duração), não o limite de leitura, e não muda com o read factor; (2) o Kodi 21 já não lê `<cache>` do advancedsettings.xml (só `filecache.*` das definições), e essa TV já tinha read factor 10x, modo 4 (rede) e 256 MB. Solução: o servidor é o haneWIN NFS (no NEW-PC); em Edit > Preferences > NFS, "Maximum NFS transfer size (bytes)" passa de 8192 para 32768 (o valor habitual nos guias do haneWIN; se algum aparelho deixar de reproduzir, voltar a 16384), e reinicia-se o servidor. **Confirmado na TV da sala (2026-12-10):** o log passou a "NFS: chunks: r/w 32768/32768", depois de um salto a cache recarregou em 0,96 s (antes 8 a 9 s) e não houve paragens em cerca de 50 s (teste curto). A linha de debug foi retirada do advancedsettings.xml. Confirmar depois no log da TV ("NFS: chunks: r/w" com 131072) e vendo se as paragens acabam.
- **Filmes do histórico de downloads vêm do nosso registo (1.5.54).** O utilizador apaga cada filme do Radarr depois do download, e o Radarr apaga com ele o histórico do filme: por isso o histórico do Radarr está sempre vazio para os filmes (era a causa das 1.5.51 a 1.5.53). Os filmes vêm de kodi_shared.activity (kind 'added', detail 'movie'), que também sobrevive ao filme ser apagado da biblioteca depois de visto. Não se sabe a qualidade nem o tamanho de um filme que já saiu da biblioteca. Para qualquer coisa sobre filmes passados, nunca usar o Radarr. Na 1.5.56: o filme do dia não estava no registo porque o Kodi só o adiciona quando uma TV ligada faz a atualização da biblioteca; por isso também se leem as pastas da biblioteca (só as alteradas no período, um ou dois níveis abaixo de cada pasta partilhada) à procura de vídeos que a biblioteca não tem, excluindo episódios (SxxExx). Os posters de filmes apagados vêm de art_cache (o agente do PC só a atualiza uma vez por dia; agora o dashboard atualiza-a também ao abrir o histórico, menos no servidor do telemóvel).
- **Histórico de downloads vem do Radarr e do Sonarr (1.5.51).** Eles já guardam o seu histórico (incluindo o tempo antes do dashboard), por isso não há tabela nova na base de dados. Conta como "descarregado" a importação para a biblioteca, não o pedido ao cliente de download; o tamanho vem do pedido ("grabbed") com o mesmo download. Só é pedido quando se abre a página Downloads, para não atrasar o arranque. Máximo de 500 linhas. Não testado com o Radarr e o Sonarr reais: só com respostas simuladas e na demo. Na 1.5.51 o utilizador viu os episódios mas nenhum filme. A causa não foi confirmada (não há acesso ao Radarr dele). A consulta "since" do Radarr repetia o filme inteiro em cada evento e junta cada evento ao filme e ao perfil de qualidade; na 1.5.52 o Radarr usa a lista paginada (1000 eventos mais recentes, filtrados pelo período) e a lista de filmes. A 1.5.52 continuou sem filmes e sem erro; na 1.5.53 pede-se um tipo de evento de cada vez e, se continuar vazio, o próprio cartão mostra o que o Radarr devolveu, para se perceber a causa sem acesso ao Radarr.
- **Grupos em vez de uma página só (1.5.49).** Cada entrada do menu mostra só os seus cartões, em vez de saltar para uma posição numa página comprida. Juntei o que se usa em conjunto (limpeza com saúde dos ficheiros; TVs com atualizações e proteções) para o menu não crescer. "Check for updates" e "Stop" passaram para o menu "⋯", porque raramente se usam e enchiam a barra; o "New version" continua visível quando há versão nova.
- **Erro do servidor durante a atualização do add-on (1.5.48).** O Kodi verifica as atualizações logo ao arrancar, ao mesmo tempo que o serviço do add-on faz a primeira ligação ao PC. Para instalar a versão nova, o Kodi para o serviço: a espera pela rede termina, ou a ligação é cortada, e a versão antiga tratava isso como servidor inacessível (pergunta da biblioteca local ou aviso de falta de ligação). Agora, se o Kodi está a parar o serviço, não se mostra nada. Limite: quem mostra o erro é a versão que está a ser substituída, por isso a correção só se nota a partir da atualização seguinte à 1.5.48 (a própria passagem para a 1.5.48 ainda pode mostrar o erro uma vez). Não confirmado com o registo da TV: deduzido do código.
- **Buffer de vídeo (1.5.46).** No Kodi 21 o tamanho do buffer é uma definição normal (`filecache.memorysize`, Settings > Services > Caching), já não vem do advancedsettings.xml. Por omissão são 20 MB, cerca de 2 a 3 segundos de um ficheiro 4K; o modo por omissão já usa o buffer para ficheiros de rede (NFS incluído), por isso só o tamanho muda. 128 MB por omissão, a pensar nas Google TV com 2 GB de memória. O add-on só aplica o valor quando a escolha nas suas definições muda (ou na primeira vez), para não desfazer um valor posto à mão no Kodi; escolher "Kodi's own" volta a pôr os 20 MB.
- **"Up next" a partir do histórico (1.5.46).** Os episódios vistos costumam ser apagados, por isso o último episódio visto de cada série vem de `kodi_shared.activity` (texto "Série S01E02 - Título") e o próximo é o primeiro episódio por ver da biblioteca depois desse. A série é identificada pelo nome, no próprio MariaDB (`REGEXP_REPLACE`, `ROW_NUMBER`), para não passar títulos com acentos pelo PowerShell. Séries cujo episódio seguinte já está a meio ficam de fora (estão em "Continue watching"). Se a consulta falhar, o cartão simplesmente não aparece e o erro fica no registo do dashboard. Só testado com dados simulados.
- **Previsão do disco (1.5.46).** Não há tamanhos de ficheiros na base do Kodi, e o que é visto é apagado. Por isso a previsão usa o espaço livre medido todos os dias (agente e página Statistics, uma linha por dia e disco) e uma reta pelos últimos 60 dias. Aparece ao fim de 7 dias de medições. Mede o efeito líquido: entradas menos o que é apagado.
- **Corrigido nesta sessão:** a HISTORIA dizia que, sem o add-on, nada ficava selecionado; o utilizador disse o contrário (ver a correção em "O que foi tentado e abandonado").

### O que foi tentado e abandonado

- **"Select first unwatched": hipóteses erradas.** Primeiro a opção do Kodi ou o skin, depois o filtro "Unwatched" a esconder os vistos. O utilizador corrigiu as duas: o filtro sempre funcionou. (Corrigido a 5 de dezembro: aqui estava escrito "sem o add-on nada ficava selecionado", o que é o contrário do que o utilizador disse. Com a biblioteca local isto nunca aconteceu, e nas primeiras versões do add-on, já com a biblioteca no PC, também funcionava; o problema apareceu mais tarde.) Só uma fotografia do ecrã real mostrou que não havia nenhuma linha destacada, ou seja, um problema de foco. Lição: pedir cedo uma foto do ecrã em vez de adivinhar.
- **Mover o cursor (1.5.16).** Ficou, mas não era o problema principal; o essencial foi devolver o foco (1.5.18).
- **Géneros a partir da biblioteca (1.5.19).** Contar filmes e séries vistos pela tabela de géneros do Kodi não resolveu, porque na biblioteca não sobra nada visto.
- **Comandos de diagnóstico.** O primeiro falhou porque a execução de scripts está bloqueada no PC (resolvido só para essa janela). O segundo usava `| ForEach-Object` sobre o resultado das queries, exatamente o defeito descrito na sessão anterior.

### O que ficou por fazer

- **Validar no hardware real:**
  - o dashboard do PC sempre ligado (1.5.12 e 1.5.13);
  - o trigger v3 numa base real (só testado com o MySQL simulado): depois de ver algo com o add-on e o setup 1.5.21, a linha nova do histórico deve ter género e duração, e os géneros devem aparecer no dashboard;
  - "Select first unwatched" nas outras duas TVs, depois de atualizarem para a 1.5.18 ou mais recente;
  - o botão "Install now" (a verificação foi testada contra o GitHub real, a instalação não);
  - o "Wait for network" a 30 segundos (1.5.24) foi testado pelo utilizador e não resolve quando a TV arranca sem nenhuma rede (ver acima);
  - a lista "Waiting for download" com o Radarr real (1.5.27);
  - a nova apresentação (1.5.30) com dados reais: o fanart do banner e os filtros do History;
  - a instalação 1.5.31 a fechar sozinha, e a mensagem de avisos ou de erro;
  - os posters em "Latest removals" e no History (1.5.32), com títulos removidos depois de instalar esta versão;
  - **foco ao abrir uma série:** instalar o setup 1.5.37 no PC e atualizar o add-on nas TVs, reabrir o Kodi, usar normalmente um dia e olhar para o cartão "Opening speed". Com isso decide-se a correção (afastar o trabalho pesado do PC, dar mais memória ao MariaDB, ou outra) e confirma-se com o utilizador antes de a fazer;
  - o instalador aberto à frente do browser ao instalar a partir do dashboard (1.5.33; vê-se ao instalar a 1.5.34 ou seguinte);
  - o instalador 1.5.26 no PC real: a lista de pastas (o código Pascal só é compilado no CI) e o dashboard a voltar logo com a versão nova;
  - o "Up next", o "Last 7 days" e o "Disk space" com o MariaDB real (1.5.46; o SQL só foi testado contra respostas simuladas), e a previsão ao fim de 7 dias;
  - as filas de posters e a vista "Posters" da Library com os posters reais (1.5.47; na demo não há imagens);
  - o buffer de vídeo de 128 MB nas TVs (1.5.46): em Settings > Services > Caching (nível Expert) deve aparecer 128 MB;
  - continuam pendentes da sessão anterior: arranque sem rede (1.5.8), Refresh ratings com IMDb (1.5.10) e "Playing" na biblioteca do PC (1.5.11).
- **Géneros e horas do que foi visto antes da 1.5.21** não se recuperam: esses títulos já foram apagados.
- **Kodi 22:** como na sessão anterior.
