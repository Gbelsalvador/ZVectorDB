# ZvectorDB

## Primitives de distribution

`src/distributed.zig` expose des briques indépendantes du transport réseau : placement déterministe par rendezvous hashing (primaire et réplicas), détection par heartbeat, suivi de terme et de vote pour une élection, validation du quorum majoritaire, interface d’envoi de WAL aux pairs, calcul d’un plan de déplacement de plages et fusion/déduplication des résultats de recherche par shard. Le module est également exporté sous `ZvectorDB.Distributed`.

Ces primitives ne constituent pas à elles seules un cluster opérationnel : l’application hôte doit fournir le transport entre nœuds, la persistance du terme et des votes, les retries/idempotence du WAL et un protocole de consensus complet avant de confirmer les écritures. Le rééquilibrage retourne les plages à déplacer; il ne copie pas les données automatiquement.

Base de données vectorielle expérimentale et moteur de recherche textuelle écrit en Zig 0.16.

## Architecture actuelle

Ce diagramme présente les principaux composants et leurs relations dans le fonctionnement actuel de la CLI:

```mermaid
flowchart LR
    CLI["CLI<br/>main.zig"]
    Engine["Engine<br/>engine.zig"]

    subgraph TEXT["Recherche textuelle"]
        Document["Document<br/>id + contenu"]
        Tokenizer["Tokenizer"]
        InvertedIndex["InvertedIndex<br/>termes et postings"]
        SearchEngine["SearchEngine"]
        BM25["BM25<br/>calcul des scores"]
        SearchResult["SearchResult"]
        SearchEngine -->|"tokenise la requête"| Tokenizer
        SearchEngine -->|"lit les postings et statistiques"| InvertedIndex
        SearchEngine -->|"score les documents"| BM25
        SearchEngine --> SearchResult
    end

    subgraph VECTOR["Recherche vectorielle"]
        VectorIndex["VectorIndex<br/>recherche exacte"]
        HNSW["HNSW<br/>recherche approchée"]
        VectorIndex -->|"vecteurs indexés"| HNSW
    end

    QueryEngine["QueryEngine<br/>planification, fusion RRF,<br/>reranking, top 10"]
    Storage["Storage"]
    Database[("zvectordb.db<br/>documents + vecteurs")]
    Graph[("zvectordb.hnsw<br/>graphe HNSW")]

    CLI --> Engine
    Engine -->|"stocke"| Document
    Engine -->|"indexe le contenu"| Tokenizer
    Tokenizer --> InvertedIndex
    Engine --> SearchEngine
    Engine --> VectorIndex
    Engine --> HNSW
    Engine --> QueryEngine
    SearchResult -->|"candidats BM25"| QueryEngine
    HNSW -->|"candidats vectoriels"| QueryEngine
    QueryEngine -->|"résultats fusionnés"| Engine
    Engine --> Storage
    Storage --> Database
    HNSW --> Graph
```

`Engine` orchestre les opérations et la persistance. Le flux textuel indexe le contenu des documents via `Tokenizer` et `InvertedIndex`; `SearchEngine` applique le scorer `BM25`. Le flux vectoriel utilise `VectorIndex` pour la recherche exacte et HNSW pour la recherche approchée. Pour `query` et `hybrid`, `QueryEngine` planifie les sources, fusionne les candidats et effectue le reranking. Les documents et les vecteurs doivent actuellement avoir des identifiants alignés dans le même ordre pour être fusionnés.

Le type `Document` actuellement utilisé par `Engine` est déclaré dans `engine.zig`; le fichier `src/document.zig` existe mais n'est pas encore relié à ce flux. `src/root.zig` exporte `Engine` comme module Zig. L'API HTTP v1 et la CLI partagent les collections persistantes et leur WAL avec checksum; les composants mmap et `WalEngine` vectoriel autonome restent expérimentaux.

### Architecture du serveur HTTP v1

Le serveur est une seconde entrée vers `Engine`, distincte de la CLI. Il reçoit des requêtes HTTP, les route vers les opérations JSON de l'API, puis délègue les opérations sur les documents et la recherche BM25 à l'`Engine` de la collection visée.

```mermaid
flowchart LR
    Client["Client HTTP"] --> Main["main.zig<br/>commande server"]
    Main --> Manager["CollectionManager<br/>registre + Engine par collection"]
    Main --> Http["HttpServer<br/>écoute 127.0.0.1:8080"]
    Http --> Pool["Pool de workers<br/>100 workers"]
    Pool --> Router["Router<br/>méthode + route"]
    Router --> Collections["Collections<br/>CRUD du registre"]
    Router --> Documents["Documents<br/>CRUD JSON"]
    Router --> Search["Recherche<br/>BM25"]
    Collections --> Manager
    Documents --> Engine["Engine de la collection"]
    Search --> Engine
    Manager --> Engine
    Engine --> Index["Tokenizer + InvertedIndex<br/>SearchEngine + BM25"]
    Engine --> Files["Fichiers persistants<br/>.db + .hnsw"]
    Manager --> Registry[("zvectordb.collections")]
```

Au démarrage, `CollectionManager` charge le registre et ouvre un `Engine` par collection. Le serveur distribue chaque connexion à un worker; le routeur choisit ensuite le gestionnaire de collections, le CRUD de documents ou la recherche. Les réponses sont sérialisées en JSON. Le endpoint de recherche actuel utilise BM25; les fonctions vectorielles et hybrides disponibles via l'`Engine` ne sont pas encore exposées par ces routes HTTP.

### API locale HTTP / HTTPS

Le mode par défaut reste HTTP sur `127.0.0.1:8080` pour le développement local. Le serveur rejette les en-têtes de plus de 16 KiB, les corps de plus de 1 MiB et limite le processus à 1 200 requêtes par minute; la validation JSON et des paramètres est effectuée par le routeur avant l'appel au moteur.

Pour activer HTTPS localement, installez Caddy, définissez `ZVECTORDB_USER` et `ZVECTORDB_PASSWORD_HASH`, puis lancez l'API et Caddy dans deux terminaux. Créez le hash avec `caddy hash-password --plaintext`. Caddy utilise sa CA interne pour `localhost`, applique l'authentification Basic puis relaie vers l'API locale:

```sh
zig build run -- server 8080
caddy run --config Caddyfile
```

L'URL HTTPS est `https://localhost:8443/api/v1`. Le navigateur ou le client local doit faire confiance à la CA locale de Caddy. Le listener Zig reste lié à loopback; le mode HTTPS est donc optionnel et le service n'est pas exposé directement à Internet. Zig 0.16 fournit un client TLS dans sa bibliothèque standard, mais pas de serveur TLS; le proxy local fournit la terminaison TLS.

Le `Caddyfile` protège les requêtes HTTPS avec Basic Auth. Le limiteur de requêtes est global au processus et utilise une fenêtre fixe par minute, pas une limite par adresse IP. Pour chaque mutation RAG, le moteur sérialise l'état complet dans le slot snapshot inactif, synchronise ce snapshot, écrit puis synchronise le WAL CRC32, et bascule `CURRENT` par renommage atomique avant de compacter le journal. Au démarrage, le dernier snapshot WAL valide répare un snapshot actif interrompu; HNSW est ensuite chargé ou reconstruit depuis les vecteurs restaurés. Le format `.db` historique est lu pour migration; les nouveaux snapshots et le WAL sont propres à chaque base.

## Démarrer la CLI

Depuis la racine du projet:

```sh
zig build run
```

La CLI utilise des couleurs ANSI pour distinguer l'invite, les résultats, les messages d'erreur et les confirmations. Dans Windows Terminal, le mode ANSI est activé automatiquement.

La CLI délègue l'orchestration à `Engine`, qui réunit documents/BM25, vecteurs/HNSW et query engine tout en conservant `zvectordb.db` et `zvectordb.hnsw`. Le `WalEngine` de bas niveau reste expérimental et n'est pas activé par la CLI. Les documents et les vecteurs sont enregistrés automatiquement après chaque insertion, puis restaurés au prochain lancement:

```text
zvectordb> add Zig est un langage de programmation système
zvectordb> add ZvectorDB recherche des documents avec BM25
zvectordb> search langage programmation
zvectordb> list
zvectordb> stats
zvectordb> quit
```

Commandes texte: `add <texte>`, `update <id> <nouveau texte>`, `delete <id>`, `search <requête>`, `search-and <mot1> <mot2>`, `index`, `list`, `stats`, `help`, `quit`. Après suppression, les documents suivants sont renumérotés.

La session expose aussi l'index vectoriel:

```text
zvectordb> dimension 3
zvectordb> vadd 1,0,0
zvectordb> vadd 0.9,0.1,0
zvectordb> vupdate 0 1,0.1,0
zvectordb> vsearch 1,0,0
zvectordb> hsearch 1,0,0
zvectordb> hybrid langage programmation --vector 1,0,0
zvectordb> query langage programmation --vector 1,0,0
zvectordb> vdelete 1
zvectordb> quantize 0.25,-0.5,1
zvectordb> train langage 100
```

`vsearch` fait une recherche exacte par similarité cosinus. `hsearch` utilise un graphe HNSW conservé en mémoire pendant la session et enregistré dans `zvectordb.hnsw`; il est restauré au prochain lancement et mis à jour avec les opérations vectorielles. `quantize` affiche les valeurs INT8 et le facteur d'échelle.

`hybrid <requête texte> --vector <csv>` lance le query engine avec BM25 et HNSW. Il faut un vecteur par document, dans le même ordre, afin que les identifiants correspondent.

`query <texte> [--vector <csv>]` affiche son plan de recherche (filtres, sources, nombre de candidats, fusion, reranking et limite), puis l'exécute. Il prend jusqu'à 50 candidats par source, fusionne les rangs par RRF, rerank les candidats avec les scores BM25 et cosinus normalisés (poids 50/50 si les deux sources ont des résultats), puis retourne jusqu'à 10 résultats. Sans vecteur de requête, il utilise BM25 seul; sans texte, HNSW seul. Les filtres restent désactivés tant que les documents ne portent pas de métadonnées indexées.

`vupdate <id> <csv>` modifie un vecteur et `vdelete <id>` le supprime. Les vecteurs suivants sont renumérotés après suppression.

`train <mot> [époques]` entraîne un modèle Word2Vec sur les documents et affiche les cinq voisins du mot. Le modèle Word2Vec reste temporaire; les documents et les vecteurs de la CLI sont conservés dans `zvectordb.db`, et le graphe HNSW dans `zvectordb.hnsw`, dans le répertoire courant. Le WAL actif journalise un snapshot complet pour chaque mutation; mmap reste expérimental.

## Benchmark HNSW

Lancez le benchmark avec:

```sh
zig build benchmark
```

Il construit un index de 10 000 vecteurs de 128 dimensions (graine fixe), échauffe le chemin de recherche avec 200 requêtes, puis exécute cinq séries de 1 000 recherches sur 1 000 requêtes déterministes. Le rapport affiche le mode de compilation, les paramètres HNSW (`M`, `ef_construction`, `ef_search`, `top_k`), le débit global et sa plage par série, ainsi que les latences moyenne, P50/P95/P99 sur les 5 000 recherches. Il affiche aussi le temps CPU du processus, son working set mémoire et les demandes au backing allocator pendant une passe séparée de 5 000 recherches après préchauffage du `SearchScratch`. Ces compteurs mesurent les allocations sous-jacentes, pas les allocations internes de l'arena. Les métriques système CPU et RAM sont disponibles sous Windows. Pour comparer des changements, utilisez le même mode de compilation et les mêmes paramètres.

Mesure actuelle sous Windows avec `ReleaseFast` et le protocole ci-dessus:

| Mesure | Résultat |
|---|---:|
| Débit global | 4 358,04 recherches/s |
| Débit par série | 4 198,55 à 4 443,30 recherches/s |
| Latence moyenne | 229,46 µs |
| P50 | 211,90 µs |
| P95 | 346,20 µs |
| P99 | 456,60 µs |
| CPU processus | 99,4 % |
| Working set RAM | 41,14 MiB |
| Demandes au backing allocator pendant les recherches mesurées | 0 appel, 0 octet |
| Scratch préalloué au début de la mesure (pic live) | 21 090 octets |

Ancienne référence `ReleaseFast`, mesurée avec le protocole précédent (une seule requête répétée 1 000 fois). Elle n'est pas directement comparable aux mesures du protocole actuel:

| Mesure | Résultat |
|---|---:|
| Débit | 8 224,45 recherches/s |
| Latence moyenne | 121,59 µs |
| P50 | 112,10 µs |
| P95 | 161,70 µs |
| P99 | 212,60 µs |
| CPU processus | 102,8 % |
| Working set RAM | 21,33 MiB |
| Allocations | 5 000 appels, 7 760 000 octets alloués, pic de 7 360 octets vivants |

Ancienne mesure observée sous Windows avec le même protocole de recherche mais sans `SearchScratch`; son compteur incluait les allocations temporaires de chaque recherche. Elle est conservée pour montrer l'effet de la réutilisation des buffers, mais ses temps proviennent d'une exécution antérieure:

| Mesure | Résultat sans scratch |
|---|---:|
| Débit | 3 752,83 recherches/s |
| Latence moyenne | 266,47 µs |
| Allocations mesurées | 26 980 appels, 51 155 200 octets |

## API HTTP v1

La recherche BM25 accepte aussi un tableau facultatif `shards` : `{"query":"zig","shards":["articles_1","articles_2"]}`. La collection dans l’URL et celles du tableau sont interrogées, puis leurs meilleurs résultats sont fusionnés; chaque résultat inclut `shard` et son `id` local. Les noms doivent désigner des collections existantes dans le même processus; jusqu’à 64 collections sont interrogées. Les requêtes sans `shards` gardent le format de réponse local. Cela fournit le routage multi-shards dans le serveur actuel, mais ne contacte pas encore des processus distants.

Pour configurer des shards locaux par défaut au démarrage, passez leurs noms après le port : `zig build run -- server 8080 --shards articles_1,articles_2`. Chaque recherche de collection interroge alors cette collection et les shards configurés. Le champ JSON `shards`, lorsqu’il est présent, remplace cette configuration pour cette requête.

La recherche peut aussi interroger des processus HTTP pairs. Exemple sur deux serveurs : démarrez le nœud distant avec `zig build run -- server 8081 --bind 0.0.0.0 --cluster-token RemplacerParUnSecretLong`, puis démarrez le nœud coordinateur avec `zig build run -- server 8080 --cluster-token RemplacerParUnSecretLong --peers articles_remote=http://10.0.0.2:8081/api/v1/collections/articles/search`. Remplacez cette valeur par le même secret aléatoire d’au moins 16 caractères sur chaque nœud. Les pairs doivent exposer une collection de même contenu logique et un endpoint de recherche compatible; le coordinateur fusionne leurs dix meilleurs résultats avec les siens par rang RRF. Les pairs sont contactés en HTTP avec le jeton Bearer et un délai de connexion de deux secondes. Le jeton protège toutes les requêtes du serveur lorsqu’il est configuré, et un jeton est obligatoire si le listener n’est pas lié à loopback. Les adresses de pairs doivent être des IPv4/IPv6 littérales (pas de résolution DNS); les IPv6 sont écrites entre crochets dans l’URL. `GET /api/v1/health` expose l’état du processus.

Pour activer Raft, chaque serveur doit avoir un identifiant numérique unique de `0` à `N-1`; `--peers` doit contenir les autres identifiants et leurs URLs HTTP. Exemple à trois nœuds : `--raft-id 0 --peers 1=http://10.0.0.2:8081/api/v1/collections/articles/search,2=http://10.0.0.3:8082/api/v1/collections/articles/search --cluster-token <secret>`. Les écritures sont acceptées uniquement sur le leader qui détient récemment une majorité. Les messages `RequestVote` et `AppendEntries` passent par des routes internes authentifiées. Une écriture est journalisée localement, répliquée et confirmée après le quorum; les followers appliquent l’instantané de collection quand l’index de commit leur est communiqué. Les termes, votes, index de commit et entrées du journal sont conservés dans `zvectordb.raft.<id>.state` et son fichier `.log` (le chemin d’état se règle avec `--raft-state`). Les délais d’élection sont décalés selon l’identifiant du nœud.

Les écritures de documents (`POST`, `PUT`, `DELETE`) poussent ensuite le snapshot complet de la collection vers les pairs configurés pour cette même collection. Le pair installe le snapshot de façon persistante, puis reconstruit ses index. Une majorité de nœuds (primaire compris) doit accuser réception pour renvoyer la réponse normale; sinon l’API renvoie `202 Accepted` avec `warning: replication_pending`. Les requêtes HTTP acceptent des snapshots jusqu’à 64 MiB. Cette réplication synchrone par snapshots ne réplique pas chaque entrée WAL et ne fournit pas d’élection ni de consensus Raft : une panne concurrente ou deux primaires peuvent diverger. TLS et la réconciliation automatique après une interruption restent à faire.

Le serveur HTTP expose le moteur sur `127.0.0.1` (port `8080` par défaut). Lancez-le avec:

```sh
zig build run -- server [port]
```

Routes disponibles:

| Méthode | Route | Fonction |
|---|---|---|
| `GET` | `/api/v1/collections` | Lister les collections |
| `POST` | `/api/v1/collections` | Créer avec `{"name":"articles"}` |
| `GET` | `/api/v1/collections/{name}` | Lire une collection |
| `DELETE` | `/api/v1/collections/{name}` | Supprimer une collection et ses fichiers |
| `GET` | `/api/v1/collections/{name}/documents` | Lister les documents |
| `POST` | `/api/v1/collections/{name}/documents` | Ajouter `{"content":"..."}` |
| `GET` | `/api/v1/collections/{name}/documents/{id}` | Lire un document |
| `PUT` | `/api/v1/collections/{name}/documents/{id}` | Remplacer son contenu |
| `DELETE` | `/api/v1/collections/{name}/documents/{id}` | Supprimer le document |
| `POST` | `/api/v1/collections/{name}/search` | Recherche BM25 avec `{"query":"..."}` |
| `GET` | `/api/v1/health` | Santé du processus HTTP |

Les collections sont enregistrées dans `zvectordb.collections`. La collection `default` continue d’utiliser `zvectordb.db` et `zvectordb.hnsw`; les autres collections ont leurs propres fichiers `zvectordb.collection.{name}.db` et `.hnsw`. L’API écoute uniquement sur l’interface locale et accepte les requêtes HTTP/1.1 avec un corps JSON limité à 1 Mio.
