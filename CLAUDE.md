# CLAUDE.md — Kodi Shared Library

Guia para quem continua este projeto. O `README.md` é a documentação para o utilizador final; o histórico das
sessões e o porquê das decisões estão em `docs/HISTORIA.md`.

- **Língua:** a interface (add-on, dashboard, mensagens, README) é em **inglês**; com o utilizador fala-se em
  **português**.
- **`docs/HISTORIA.md` sempre atualizada:** em cada alteração publicada (ou decisão tomada com o utilizador),
  acrescentar na secção da sessão em curso o pedido, o que foi feito, a decisão e o porquê, o que foi abandonado e
  os pendentes, no mesmo commit ou logo a seguir. Uma sessão nova começa uma secção nova com a data; nunca apagar
  o que lá está.
- **Usabilidade:** antes de publicar uma alteração de interface, percorrer o fluxo como o utilizador (primeira vez,
  uso repetido, erros) e corrigir o que for incómodo sem esperar que ele peça: escolher em vez de escrever, limpar
  depois de agir, preencher com o que já se sabe, menos cliques.
- **Segredos:** nunca escrever chaves, palavras-passe, tokens, IPs ou dados de contas em ficheiros do repositório,
  commits ou documentação.

## O que a app faz

Uma só biblioteca de vídeo para todos os Kodi da casa (o alvo real são 3 Google TV com Kodi 21.2). O Kodi guarda a
biblioteca numa base MariaDB num PC Windows, que também serve os ficheiros por NFS. Por cima disso, o projeto
acrescenta:

- **Configuração automática** de cada TV, a partir de um ficheiro que o instalador deixa na partilha NFS.
- **Salvaguardas contra apagamentos em massa.** Triggers `BEFORE DELETE` no MariaDB bloqueiam um clean feito com a
  partilha offline, e funcionam mesmo sem o add-on. A lista de fontes é igual em todas as TVs e as versões do Kodi
  são verificadas.
- **Update e clean da biblioteca coordenados entre TVs.** Não há TV "mestre": quem está ligada pede a tarefa através
  de uma tabela com lease.
- **Backups.** Uma cópia diária no PC, geridas também a partir das TVs. O restauro faz-se só no PC.
- **Histórico** do que foi adicionado, removido, visto, etc., guardado durante um ano.
- **Dashboards:**
  - na TV, dentro do add-on;
  - no PC, no browser em `localhost:8790`, com uma versão só de leitura para o telemóvel na rede de casa,
    protegida por PIN.
- **Media e Radarr/Sonarr no PC:**
  - posters, detalhe dos títulos, refresh de ratings, escolha do trailer de filmes e séries (também na TV), estatísticas,
    limpeza sugerida e saúde dos ficheiros;
  - integração com Radarr/Sonarr.
- **Recurso à biblioteca local** da TV quando o servidor não está acessível.

## Arquitetura

```
addon/service.sharedlibrary/          add-on Kodi (Python 3.11, sem dependências externas)
  service.py                          ponto de entrada do serviço → sharedlib/service_main.py
  default.py                          menu do add-on (Program add-ons) → sharedlib/actions.py
  context_trailer.py / context_watch_trailer.py   menu de contexto dos filmes e séries (Choose / Watch trailer)
  resources/lib/sharedlib/
    service_main.py   ciclo do serviço: heartbeat, tarefas coordenadas, salvaguardas, arranque sem rede, offline
    actions.py        ecrãs e diálogos (dashboard, Library, History, backups, trailers, marca NEW)
    server.py         tudo o que fala com o MariaDB (sem imports do Kodi; testável) e o SQL dos triggers
    mysql.py          cliente MySQL mínimo em Python puro
    kodi.py           wrappers da API do Kodi (JSON-RPC, diálogos, now playing)
    emptyshows.py     séries que ficaram na biblioteca sem episódios (1.5.82): quais, estado da pasta, remoção aos poucos
    imdbload.py       carrega as notas do IMDb em segundo plano quando começa uma atualização (1.5.90), com o módulo
                      `script.module.imdbratings` do scraper de filmes (dependência opcional)
    rematch.py        executa na TV um pedido "Fix match" do PC (1.5.84): nomes novos (1.5.85), refresh da série pelo Kodi e resultado
    library.py        biblioteca local: watched state, definições de conteúdo, contagem de títulos
    xmlfiles.py       edição segura de advancedsettings.xml / sources.xml (.bak + escrita atómica)
    discovery.py      encontra o kodi-shared-library.json na partilha NFS
    trailers.py       trailers do TMDB, com a mesma ordenação do PC
    subtitles.py      ao começar um vídeo: faixa de legendas pela ordem de línguas e atraso fixo (1.5.78; espera que o
                      Kodi dê as legendas como ligadas, 1.5.79); recua 1 s quando a faixa é mudada à mão, só até ao
                      Kodi 21 (`RESEEK_MAX_KODI`; o 22 já o faz, 1.5.80)
                      e recua também no arranque, quando foi o add-on a pôr a faixa ou a ligar as legendas (1.5.89);
                      nada disto se aplica aos vídeos do YouTube, como os trailers (1.5.92)
    mkvtags.py        região das faixas de legendas (pt-PT, pt-BR) lida do próprio MKV (`LanguageIETF`), que o Kodi 21
                      ignora; só quando há várias faixas portuguesas e os nomes não as distinguem (1.5.81; sem imports
                      do Kodi). Se falhar, escolhe só pelos nomes
addon/repository.kodisharedlibrary/   repositório Kodi (instala e atualiza o add-on)
pc/                                   lado Windows (PowerShell 5.1)
  Install-KodiSharedServer.ps1        instalação: MariaDB, schema.sql, firewall, tarefas agendadas, config na partilha;
                                      copia os scripts para C:\ProgramData\KodiSharedLibrary (só administradores)
  schema.sql                          base de controlo kodi_shared (schema_version 13) e permissões da conta das TVs
  common.ps1                          Invoke-MariaQuery, ConvertTo-SqlText, Add-Activity, ...
  Start-KodiDashboard.ps1             servidor HTTP do dashboard (loopback; modo -Demo sem MariaDB)
  dashboard.html                      a página inteira (HTML + CSS + JS num só ficheiro)
  DashboardFeatures.ps1               estatísticas, limpeza, saúde dos ficheiros, Radarr/Sonarr, acesso pelo telemóvel
  LibraryMedia.ps1                    arte, detalhe, ratings (refresh + rating principal), trailers, reparação do histórico
  LibraryMatch.ps1                    Fix match: série e ordem dos episódios no TMDB, tvshow.nfo e pedido às TVs (1.5.84);
                                      episódio de cada ficheiro, nomes novos, desfazer, Sonarr e episódios não reconhecidos (1.5.85)
  ManualDownloads.ps1                 Downloads > Add a download: torrents pelo Radarr/Sonarr, vídeos com yt-dlp, alojamentos pelo JDownloader
  Sync-KodiBackups.ps1                agente do PC (tarefa agendada a cada 15 min e no arranque, como SYSTEM)
  Backup- / Restore- / Uninstall-KodiSharedServer.ps1
installer/KodiSharedLibrary.iss       instalador Inno Setup (a versão vem de KSL_VERSION)
build.py                              zips dos add-ons e site do repositório Kodi em dist/site
tests/test_core.py                    testes Python (servidor MySQL falso, XML, SQL das salvaguardas, add-on)
tests/Test-Dashboard.ps1              testes do dashboard e do agente em Windows PowerShell 5.1 com MariaDB simulado
```

**Dados.** A biblioteca é a do próprio Kodi (`myvideos131` no Kodi 21). O projeto guarda o seu estado em
`kodi_shared`:

| Tabelas | Para quê |
|---|---|
| `meta` | valores soltos (`schema_version`, `ratings_at`, `tmdb_key`, ...) |
| `clients` | heartbeat de cada TV, o que está a passar agora e o estado que o add-on reporta (`addon_status`, `status_at`, 1.5.39) |
| `sources` | lista de fontes partilhada por todas as TVs |
| `tasks` | leases do update/clean coordenado |
| `backup_settings`, `backups`, `backup_requests` | backups e pedidos feitos a partir das TVs |
| `trailer_choice`, `show_trailer_choice` | trailers escolhidos dos filmes e das séries (1.5.91), por id TMDB |
| `match_requests` | pedidos "Fix match" do PC e o que a TV respondeu (1.5.84); `renames`: ficheiros a que o PC mudou o nome (1.5.85) |
| `art_cache` | cópia dos endereços dos posters, para os títulos removidos continuarem com poster no dashboard |
| `activity` | histórico |
| `client_addresses` | que TV teve cada endereço e quando (setup 1.5.88) |
| `guard_config`, `guard_override`, `delete_log` | salvaguardas contra apagamentos em massa |

- **Permissões:** a conta das TVs só tem as permissões listadas no fim de `schema.sql`.
- **Configuração do dashboard** (endereços e chaves do Radarr/Sonarr/TMDB, PIN, opções de ratings): fica em
  `dashboard.json` na pasta só de administradores, nunca no repositório.

## Compilar, testar e instalar

Antes de publicar, correr sempre os dois conjuntos de testes. O CI corre ambos e falha se algum falhar.

```powershell
py -m unittest discover -s tests
```

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-Dashboard.ps1
```

- **Zips dos add-ons e site do repositório:** `py build.py`, que gera `dist/site`. O instalador `.exe` é compilado
  pelo CI (Inno Setup).
- **Ver o dashboard sem MariaDB:**
  `powershell -File pc\Start-KodiDashboard.ps1 -Demo -Port 8795`, depois abrir `http://localhost:8795`.

**Releases** (`.github/workflows/build.yml`):

- **Nova versão do add-on:** subir `version` e acrescentar uma linha em `<news>` em
  `addon/service.sharedlibrary/addon.xml`, e fazer push para `main`. O CI cria a release `vX.Y.Z` com o instalador,
  o zip do add-on e o zip do repositório, e publica o repositório Kodi no GitHub Pages. O instalador só vai na
  release se mudou algo que o setup instala desde a tag anterior (`pc/`, `installer/`, o repositório Kodi, o
  logótipo); senão a release é só para as TVs, e o aviso de versão nova do dashboard ignora-a (só considera releases
  com setup).
- **Só alterações no PC:** fazer push para `main` e depois criar e enviar uma tag **anotada** à mão,
  `git tag -a vX.Y.Z -m "..."`, com as notas na mensagem (uma alteração por linha, em inglês). A versão do setup vem
  da tag e o CI publica a release já com essas notas, que o aviso de versão nova do dashboard mostra. Não publicar
  sem notas e editá-las depois: um dashboard que veja a release nesse intervalo mostra-a sem notas.
  - A próxima versão do add-on tem de ser maior do que a última tag. A última é a v1.5.95 (add-on e setup 1.5.95).
- **Commits:** autor `fernandomiguelsilva76` com o email noreply do GitHub.
- **Tags remotas:** apagar tags remotas é bloqueado. Se uma release falhar, publicar uma versão nova.

**Instalar:**

- **No PC:** correr `KodiSharedLibrary-Setup-x.y.z.exe`. Correr de novo atualiza sem perder nada.
- **Em cada TV:** instalar o repositório (pelo zip na partilha ou pelo site do GitHub Pages), depois o add-on
  **Shared Video Library**, depois **Set up this TV**. As atualizações chegam pelo repositório.

## Decisões que não se devem desfazer

1. **Gatilhos do histórico no UPDATE, não no INSERT** (`server.py`, `LOG_VERSION 'ksl-log-v2'`). O Kodi insere uma
   linha vazia e só depois preenche o título; registar no INSERT perde os filmes e séries e escreve episódios como
   "S0?E0?".
2. **Salvaguardas no MariaDB, não no add-on.** Os triggers `BEFORE DELETE` protegem mesmo com o add-on desinstalado
   ou com Radarr/Janitor a apagar. O clean automático do Kodi (`cleanonupdate`) fica desligado; o clean só corre
   coordenado, com todas as fontes acessíveis.
3. **Nunca apagar dados do Kodi a partir do PC.** O refresh de ratings só atualiza ou acrescenta linhas em `rating`,
   e recusa versões da base que não estão em `$script:RatingSchemas`. A desinstalação não apaga o MariaDB, as bases
   nem os backups.
4. **O agente do PC carrega `DashboardFeatures.ps1` e `LibraryMedia.ps1` só se existirem**, e cada passo extra corre
   num `try`. Os backups não podem parar por causa de uma funcionalidade secundária.
   - Todo o script que o agente carrega tem de estar na lista de cópia do `Install-KodiSharedServer.ps1`. Há um teste
     que o verifica; foi isto que partiu a 1.5.1.
5. **Resultados de `Q` / `Invoke-MariaQuery`.** A função devolve todas as linhas como **um único objeto**. Usar
   `foreach ($r in (Q ...))` ou `$x = Q ...`; nunca `Q ... | ForEach-Object` nem `@(Q ...)`, que só veem a primeira
   linha. Foi a causa do erro do Refresh ratings na 1.5.9. O mesmo vale para `Rows`: nunca `Rows ... | ...` nem `@(Rows ...)`.
   Foi a causa do elenco e das notas juntos numa só entrada, e de a troca de trailers bloqueados da 1.5.93 falhar; um teste
   procura agora estes casos em todos os `.ps1`.
6. **PowerShell 5.1** (é o que corre no PC do utilizador):
   - números em SQL com cultura invariante (`Format-Num`), porque o Windows em português usa vírgula;
   - caminhos comparados na forma completa dos dois lados (nomes 8.3);
   - ficheiros `.ps1` só com ASCII, porque UTF-8 sem BOM é lido mal;
   - listas de um só elemento devolvidas com `,` para continuarem a ser listas em JSON.
7. **Trailers:** escolhas guardadas em `kodi_shared.trailer_choice`, por id TMDB. O agente repõe-nas depois de um
   novo scraping e atualiza o `.nfo` (só `.nfo` XML `<movie>`). O formato do caminho do YouTube já usado no filme
   mantém-se. A chave TMDB chega às TVs por `kodi_shared.meta`, legível só pela conta das TVs.
   - **Séries (1.5.91): um trailer por série** (decisão do utilizador), em `tvshow.c16`. A API do Kodi 21 não o lê nem o
     muda, por isso o add-on usa a base partilhada, só esse campo e só na `myvideos131` (`SHOW_TRAILER_DBS` na TV,
     `$script:TrailerKinds` no PC), e confirma o título: um Kodi na biblioteca local tem outros ids.
   - Tabela própria (`show_trailer_choice`), porque no TMDB um filme e uma série podem ter o mesmo número.
   - Se a série não tiver vídeos no TMDB, a lista mostra os das temporadas (até 10).
   - O `tvshow.nfo` só recebe o trailer se for XML `<tvshow>`; o do Fix match (só o endereço) não é tocado.
8. **Rating principal:** o Kodi mostra um só rating (`movie.c05` / `tvshow.c04` apontam para uma linha de `rating`).
   A opção do PC (IMDb por omissão, TMDB quando não há IMDb) só muda esse ponteiro. Não fazer média de ratings: o
   Kodi mostrá-la-ia como se fosse um dos dois.
9. **Arranque sem rede:** o Kodi só abre a base partilhada quando arranca e, no Android, não se reinicia sozinho.
   - O Kodi nunca volta a tentar uma base que falhou no arranque (`CDatabaseManager` marca-a como falhada), e
     recarregar o mesmo perfil não a reabre. Por isso o add-on liga o "Wait for network" do próprio Kodi
     (`powermanagement.waitfornetwork` = 30 s, add-on 1.5.24), que corre antes de o Kodi abrir as bases.
     **No Android não resolve quando a TV ainda não tem rede nenhuma:** o Kodi lê a lista de redes uma vez ao
     arrancar e, vazia, salta a espera (testado pelo utilizador). A solução é do lado da TV (rede ligada em
     standby, cabo, ou abrir o Kodi depois da rede); não prometer o contrário nas mensagens.
   - O add-on espera até 2 minutos pelo servidor e, se o Kodi ficou sem biblioteca, propõe fechá-lo.
   - Com "Later", **não** correm as tarefas automáticas (`library_missing`).
10. **Nomes de TV no dashboard** passam sempre por `tvLabel()` (ícone de TV, ou de PC), para o símbolo aparecer em todo o lado.
    **"Playing" na biblioteca do PC** vem do que as TVs enviam por minuto ("Title (Year)" ou
    "Show S01E02 - Title"). Se o formato mudar em `kodi.now_playing()`, mudar também `playingNow()` em
    `dashboard.html` e a procura do título em `Get-Clients` (poster e fanart de "Watching now").
11. **O dashboard do PC só escuta em loopback**, e a versão para o telemóvel é só de leitura e protegida por PIN.
    Os segredos ficam na pasta só de administradores.
12. **Dashboard sempre disponível.** A página faz ping a cada 5 min mesmo em segundo plano (`/api/ping`); o
    dashboard do PC arranca com o Windows (tarefa "Kodi Shared Library PC Dashboard", no logon do utilizador que
    instalou, elevada, `-AlwaysOn`, e de 5 em 5 min com `IgnoreNew`); não corre como SYSTEM porque a Reciclagem e o
    browser são do utilizador. O instalador reinicia-o com a versão nova: tem de esperar que a tarefa deixe de
    estar "Running" antes de `Start-ScheduledTask` (com `IgnoreNew` um arranque cedo demais é ignorado) e confirma
    em `/api/ping`, que devolve a versão. A página recarrega-se quando essa versão muda. Uma cópia aberta à mão só pára 1 h depois de a última página fechar. A versão do telemóvel tem um gatilho de 5 em 5 min
    (`IgnoreNew`) que a repõe se parar. Arranques, paragens e motivo ficam em `dashboard.log`.
13. **Foco da lista ao abrir uma série** (`firstunwatched.py`, thread do serviço, 3 verificações por segundo). Com a
    biblioteca no MariaDB, o Kodi abria a série com o episódio certo escolhido mas o foco num controlo escondido
    (nenhuma linha destacada). O helper devolve o foco à vista visível do Estuary (`VIEW_IDS`) depois de fechar o
    diálogo "Loading" (logo que fecha, a 0,1 s, sem esperar pelo `SETTLE`: add-on 1.5.74), e move o cursor para o primeiro por ver se o Kodi o deixou no topo. Desliga-se em
    Settings > General. A verificação em This TV > Check "Select first unwatched" mostra o que aconteceu.

14. **Aviso de versão nova no dashboard do PC** (`Get-UpdateInfo` / `Install-Update` em `Start-KodiDashboard.ps1`).
    Lê a lista de releases do repositório público (um GET, nada é enviado; cache de 30 min) e mostra as notas de todas as versões desde a instalada. O instalador é
    descarregado sempre do URL fixo das releases deste repositório, nunca de um URL vindo da resposta, e só pelo
    dashboard local (não pelo do telemóvel).

15. **Estatísticas do que foi visto vêm do histórico, não da biblioteca.** Em casa, o que é visto é apagado de
    propósito pouco depois (o Kodi remove o título e o visto vai com ele). Por isso o trigger `ksl_log_watched` (v3,
    add-on 1.5.21) chama `kodi_shared.log_watched`, que guarda em `activity` o género (`movie.c14` ou o `tvshow.c08`
    da série) e a duração em segundos (`c11` / `c09`). `Get-Stats` lê vistos por mês, horas e géneros daí, e só usa a
    biblioteca para o que foi visto antes do primeiro registo do histórico. O marcador do trigger v3 contém também
    `ksl-log-v2`, para as TVs com add-on antigo não o substituírem.
    - Os géneros contam títulos, não episódios (`Get-WatchedGenres`, setup 1.5.87): cada série uma vez por género desde o
      primeiro episódio visto, cada filme uma vez, em separado e só dos últimos 12 meses. As horas e os vistos por mês
      continuam a contar episódios.

16. **MariaDB sem encriptação** (setup 1.5.41: `skip-ssl` no my.ini e nos `.cnf` do PC). O MariaDB 11.4+ encripta
    cada ligação por omissão e o Kodi abre dezenas de ligações curtas por cada lista; montar a encriptação no
    processador da TV fazia aparecer o "Loading" (cerca de 1 s) e perder o foco. Medido: cada ligação passou de
    cerca de 2,3 s para 0,25 s, e o utilizador confirmou na TV. Não voltar a ligar a encriptação sem medir.
    O setup 1.5.75 liga também a cache de consultas (`query_cache_type=1`, `query_cache_size=64M`): as listas de
    séries e de temporadas demoravam 55 a 90 ms no servidor e o Kodi repete as mesmas consultas; qualquer escrita
    numa tabela invalida o que estava guardado dela.

17. **Séries sem episódios** (`emptyshows.py`, add-on 1.5.82). O clean do Kodi 21 apaga o hash da pasta da série quando
    lhe retira os episódios e depois só verifica pastas com hash: a série fica com 0 episódios para sempre.
    - Só sai uma série sem episódios **e** sem pasta, dentro de uma fonte partilhada que responde (verificado antes e
      depois). Com a pasta presente, mesmo vazia, o Kodi volta a adicioná-la.
    - Remove-se pelo Kodi da TV (`VideoLibrary.RemoveTVShow`), nunca pelo PC. O Kodi responde OK mesmo quando o trigger
      recusa: confirmar sempre na base de dados.
    - As escolhidas pelo utilizador saem logo, todas (1.5.86): esperar com o Kodi aberto durante horas não é viável. Acima
      do limite, a salvaguarda é suspensa (`allow_mass_delete`, 1 minuto) só à volta de cada remoção e reposta a seguir,
      sem mexer numa autorização que o utilizador tenha dado.
    - A automática nunca suspende a salvaguarda: até 4 a seguir a um clean, sempre uma abaixo do limite; o resto fica para
      outra vez.
    - A data vem de `delete_log` (último episódio removido com o nome da série). Sem data, nunca é automático.
    - O lease do `clean` é só emprestado (`borrow_lease`), para não contar como um clean feito.

18. **Não usar `datetime.strptime` no add-on.** Dentro do Kodi passa a `None` a partir da segunda vez que o add-on corre
    (erro do Python com vários interpretadores). Há um teste que o impede.

19. **Fix match** (`LibraryMatch.ps1` no PC, `rematch.py` na TV, 1.5.84). O PC só escreve o `tvshow.nfo` e um pedido em
    `match_requests`; quem mexe na biblioteca é o Kodi de uma TV (`VideoLibrary.RefreshTVShow` com `refreshepisodes`).
    - O `tvshow.nfo` tem só o endereço do TMDB, com `/episode_group/<id>` quando a ordem não é a do TMDB, e nada depois.
    - O número do episódio vem só do nome do ficheiro. Primeiro escolhe-se a ordem que bate certo; os ficheiros que
      sobram mudam de número no nome (1.5.85), sempre depois de o utilizador confirmar e com desfazer. Nada automático.
    - Mudar nomes é tudo ou nada (`Invoke-RenamePlan`), e o pedido fica gravado (`preparing`) antes do primeiro ficheiro.
    - O visto e o ponto de retoma estão na tabela `files` do Kodi, pelo nome: a TV muda lá o nome (`move_files`) antes do
      refresh. O PC só lê essa tabela.
    - Os pedidos com nomes novos esperam como `waiting` e não `pending`: um add-on 1.5.84 pegaria neles e perdia o visto.
    - O Sonarr procura os ficheiros pelo nome: deixa-se de monitorizar só esses episódios **antes** de mudar o nome.
    - O refresh apaga e recria a série (id novo) e conta para a salvaguarda: séries maiores do que o limite são
      recusadas. Não usar `allow_mass_delete` para isto.
    - Durante o refresh a TV fica com os leases de `scan` e `clean` (`borrow_lease`), para que nenhuma TV, mesmo com um
      add-on antigo, atualize, limpe ou retire a série enquanto está sem episódios.
    - O Kodi responde OK antes de acabar: o resultado confirma-se na base de dados, e o visto que falte é reposto.

20. **Nome da TV no histórico** (`client_addresses`, setup 1.5.88). `activity` e `delete_log` guardam o endereço da TV, que o
    router pode mudar. O PC regista que TV teve cada endereço e quando (agente e dashboard, a partir de `clients`), e cada
    registo recebe o nome da TV desse período, ou do mais próximo (`Find-AddressTv`).
    - O histórico nunca é reescrito: os endereços anteriores à tabela são escolhidos pelo utilizador em Statistics
      (`source = 'manual'`), e a escolha pode ser desfeita.
    - "Watched per TV" soma por TV (`device_id`), não por endereço.

21. **Notas do IMDb em segundo plano** (`imdbload.py`, add-on 1.5.90). O scraper de filmes do Kodi, versão 4, carrega o
    ficheiro inteiro do IMDb a meio da atualização (89 s em 108 s na KODI SALA). O add-on começa esse carregamento antes:
    o scraper encontra o módulo ocupado, espera no máximo 5 s e usa a cópia que a TV já tem.
    - Sem cópia nenhuma (primeira vez), não se carrega em segundo plano: os filmes ficariam sem nota do IMDb.
    - Pára quando começa um vídeo. Um filme que ainda não esteja na cópia fica com a nota do TMDB até ao refresh do PC.

22. **Trailers bloqueados no país** (`Update-BlockedTrailers` no agente, `mark_blocked` na TV, 1.5.93). O trailer automático é
    o primeiro do TMDB, escolhido pelo scraper do Kodi, que não vê o país. O agente troca-o pelo primeiro da lista que funcione.
    - Nunca troca um escolhido pelo utilizador: as trocas automáticas têm `chosen_by = 'PC agent (automatic)'`.
    - O país e a lista de países de cada vídeo vêm de pedidos ao YouTube sem chave e não oficiais. Sem resposta, ou sem lista,
      o vídeo conta como "não se sabe" e nada muda. O `playabilityStatus` dessa resposta não serve (diz UNPLAYABLE em vídeos bons).
    - O que o YouTube respondeu fica 7 dias em `youtube-countries.json`, na pasta só de administradores.
    - **Search YouTube** (1.5.95, `search_options` na TV, `Find-YouTubeTrailers` no PC, as mesmas regras): só por escolha do
      utilizador, nunca automático, porque a pesquisa também traz outros filmes. Primeiro os que têm o título no nome.

## Pendentes

- **Trailers bloqueados (1.5.93 a 1.5.95) e Search YouTube:** por confirmar com o MariaDB real e numa TV. Primeiro caso: "The Cycle (2026)". A consulta ao
  YouTube foi testada a sério no PC.

- **Trailers das séries (1.5.91):** por confirmar com o MariaDB, o TMDB e o Kodi reais (só testado com respostas
  simuladas e na demo): menu de contexto, "Watch trailer" logo a seguir a escolher, e a reposição depois de um refresh.

- **Notas do IMDb em segundo plano (1.5.90):** por confirmar numa TV (publicado sem esse teste, a pedido do utilizador). O módulo real foi testado no PC com dois
  processos: o segundo respondeu em 5,4 s com a cópia guardada, enquanto o primeiro carregava.

- **Fix match (1.5.84 e 1.5.85):** por confirmar com o MariaDB, o Kodi, o TMDB e o Sonarr reais (só testado com
  respostas simuladas e na demo). Primeiro caso: "One Hundred Years of Solitude" (S02E02 a S02E07 e S01E16).

- **Séries sem episódios (1.5.86):** a remoção foi confirmada na KODI SALA (22-12). Por confirmar: o ecrã com a barra de
  progresso e a remoção automática aos 30 dias.

- **Validar no hardware real.** Nada da 1.5.x foi confirmado nas TVs ou no PC do utilizador, só com os testes e o
  modo demo. Em especial:
  - o arranque do Kodi sem rede (add-on 1.5.8);
  - o Refresh ratings e o rating IMDb no Kodi (setup 1.5.10);
  - a marca "Playing" na biblioteca do PC (setup 1.5.11).
- **Confirmar com o MariaDB real (1.5.46):** "Up next" (usa `REGEXP_REPLACE` e `ROW_NUMBER` sobre
  `kodi_shared.activity`), "Last 7 days" e "Disk space" (tabela `disk_space`, previsão ao fim de 7 dias).
- **Confirmar o trigger v3 numa base real** (só testado com o MySQL simulado): depois de ver algo numa TV com o
  add-on 1.5.21, `kodi_shared.activity` deve ter `genre` e `runtime` preenchidos nessa linha.
- **Kodi 22.** Quando sair a versão final, acrescentar a versão da nova base de dados ao add-on (também a
  `SHOW_TRAILER_DBS`) e a `$script:RatingSchemas` e `$script:TrailerKinds` em `LibraryMedia.ps1` **antes** de as TVs atualizarem.
- **Som em HDMI ARC (KODI SALA):** testado a 14-12: renegociar o ARC, reiniciar o CEC, desligar o eARC e
  desligar/ligar a soundbar não resolvem; só reiniciar a TV resolve (a falha é o controlador CEC da TV). Decidido
  (14-12): primeiro o utilizador desliga o arranque rápido da TV e monta o bloqueador de CEC (Lindy) do lado da
  box; só se a falha voltar, o agente do PC deteta o ciclo por adb (TV acordada há mais de 1 min, saída ARC,
  dezenas de Report Short Audio Descriptor recusados em 30 s) e reinicia a TV. Nada no add-on (o utilizador
  quase nunca está no Kodi). Notificações por adb não aparecem no ecrã (só no painel); mostrar uma pergunta
  exigiria uma app Android nossa na TV.
- **Partilha com a comunidade:** discutida e adiada por decisão do utilizador.
- **Pedidos recusados** pelo utilizador, que não se devem reabrir sem ele pedir: notificações no telemóvel,
  Wake-on-LAN e integração com Trakt.
