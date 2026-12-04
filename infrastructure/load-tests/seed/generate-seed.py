#!/usr/bin/env python3
"""
Gerador determinístico de dataset sintético para testes de carga do Rewit (F2-DEPLOY-04.2).

Garantias:
  - 100% sintético, zero PII real (domínio reservado `@loadtest.rewit.invalid`).
  - Reprodutibilidade byte-a-byte para a mesma combinação (--dataset, --seed, --reference-epoch).
  - Respeito integral às migrations imutáveis V1–V46 (constraints, triggers V3/V43/V44/V45,
    normalização V22, interesses V40, rankings V42 e minimização de coordenadas GPS V43).
  - Emissão opcional de tokens JWT HS256 aderentes ao contrato exato de `JwtTokenService`
    + `SecurityConfig` (lendo `JWT_SECRET` exclusivamente de variável de ambiente, jamais argv).

Uso típico:
  python3 infrastructure/load-tests/seed/generate-seed.py \
    --dataset small \
    --seed 20260402 \
    --reference-epoch 1796256000 \
    --sql-out /tmp/work/seed.sql \
    --manifest-out /tmp/work/manifest.json \
    --tokens-out /tmp/work/tokens.json \
    --jwt-secret-env LOAD_TEST_JWT_SECRET
"""

from __future__ import annotations

import argparse
import base64
import datetime
import hashlib
import hmac
import json
import math
import os
import random
import struct
import sys
import uuid
import zlib
from pathlib import Path
from typing import Any


DATASET_PROFILES: dict[str, dict[str, int]] = {
    "small": {
        "places": 200,
        "products": 100,
        "users": 100,
        "reviews": 1000,
        "moderation_queue": 12,
        "check_ins": 400,
        "reactions": 600,
        "discussions": 500,
        "review_tags": 1500,
        "notifications": 200,
    },
    "benchmark": {
        "places": 2000,
        "products": 1000,
        "users": 1000,
        "reviews": 20000,
        "moderation_queue": 80,
        "check_ins": 5000,
        "reactions": 15000,
        "discussions": 10000,
        "review_tags": 30000,
        "notifications": 2000,
    },
}

# Clusters urbanos brasileiros representativos (lat, lon, cidade, UF, peso, raio_km)
CITY_CLUSTERS: list[tuple[float, float, str, str, float, float]] = [
    (-23.550520, -46.633308, "São Paulo", "SP", 0.45, 12.0),
    (-22.906847, -43.172896, "Rio de Janeiro", "RJ", 0.20, 10.0),
    (-19.916681, -43.934493, "Belo Horizonte", "MG", 0.15, 8.0),
    (-25.428954, -49.267137, "Curitiba", "PR", 0.10, 7.0),
    (-8.047562, -34.876964, "Recife", "PE", 0.10, 7.0),
]

NEIGHBORHOODS: dict[str, list[str]] = {
    "SP": ["Pinheiros", "Vila Madalena", "Bela Vista", "Moema", "Itaim Bibi", "Consolação", "Santana"],
    "RJ": ["Copacabana", "Botafogo", "Ipanema", "Tijuca", "Flamengo", "Barra da Tijuca"],
    "MG": ["Savassi", "Lourdes", "Funcionários", "Pampulha", "Centro", "Serra"],
    "PR": ["Batel", "Água Verde", "Centro Cívico", "Bigorrilho", "Cabral"],
    "PE": ["Boa Viagem", "Casa Forte", "Graças", "Recife Antigo", "Espinheiro"],
}

# Catálogo canônico de categorias (V40 chk_user_interest_category_code)
INTEREST_CATEGORIES: list[tuple[str, str]] = [
    ("RESTAURANT", "Restaurantes"),
    ("FAST_FOOD", "Lanches Rápidos"),
    ("CAFE", "Cafeterias"),
    ("BAKERY", "Padarias"),
    ("BAR", "Bares"),
    ("ICE_CREAM", "Sorveterias"),
    ("SUPERMARKET", "Supermercados"),
    ("FASHION", "Moda"),
    ("BOOKS", "Livrarias"),
    ("TECHNOLOGY", "Tecnologia"),
    ("SHOPPING_MALL", "Shoppings"),
    ("BEAUTY", "Beleza"),
    ("PET", "Pet Shops"),
    ("AUTOMOTIVE", "Automotivo"),
    ("PARK", "Parques"),
    ("FITNESS", "Academias"),
    ("CULTURE", "Cultura"),
    ("EVENTS", "Eventos"),
    ("GAMES", "Jogos"),
    ("TRAVEL", "Viagens"),
    ("HEALTH", "Saúde"),
]

# Prefixos em PT-BR com acentuação intencional para exercitar GIN trigram + unaccent (V22)
PLACE_NAME_PREFIXES: dict[str, list[str]] = {
    "RESTAURANT": ["Restaurante Sabor", "Bistrô Estação", "Cantina Tradição", "Cozinha do Vale"],
    "FAST_FOOD": ["Hamburgueria Brasa", "Lanchonete Esquina", "Sanduicheria Praça"],
    "CAFE": ["Café Açaí", "Cafeteria Grão Dourado", "Café São Bento", "Torrefação Aurora"],
    "BAKERY": ["Padaria Pão Quente", "Confeitaria Doce Manhã", "Panificadora Trigo Real"],
    "BAR": ["Bar da Esquina", "Boteco Chopp Gelado", "Pub República"],
    "ICE_CREAM": ["Sorveteria Açaí Tropical", "Gelateria Verão", "Picolé Artesanal"],
    "SUPERMARKET": ["Supermercado União", "Mercado Central", "Empório Bairro"],
    "FASHION": ["Ateliê Estilo", "Loja Horizonte", "Boutique Avenida"],
    "BOOKS": ["Livraria Estação", "Sebo Cultura", "Livraria Página Aberta"],
    "TECHNOLOGY": ["Centro Tech", "Loja Inovação", "Espaço Digital"],
    "SHOPPING_MALL": ["Galeria Paulista", "Shopping Jardins", "Centro Comercial Sul"],
    "BEAUTY": ["Salão Beleza Viva", "Estúdio Cuidado", "Barbearia Clássica"],
    "PET": ["Pet Shop Amigo Fiel", "Clínica Pet Care", "Empório Animal"],
    "AUTOMOTIVE": ["Oficina Precisão", "Auto Center Rota", "Centro Automotivo Real"],
    "PARK": ["Parque das Árvores", "Praça da Liberdade", "Bosque Municipal"],
    "FITNESS": ["Academia Movimento", "Estúdio Força", "Centro Esportivo"],
    "CULTURE": ["Teatro Municipal", "Galeria de Arte", "Centro Cultural"],
    "EVENTS": ["Espaço Eventos", "Auditório Central", "Casa de Shows"],
    "GAMES": ["Arena Jogos", "Clube Tabuleiro", "Espaço Arcade"],
    "TRAVEL": ["Agência Destino", "Pousada Horizonte", "Hotel Central"],
    "HEALTH": ["Clínica Saúde Plena", "Farmácia Bem-Estar", "Laboratório Vida"],
}

PRODUCT_PREFIXES: list[tuple[str, str, str]] = [
    ("Café Especial Torra Média", "CAFE", "Fazenda Sol"),
    ("Pão de Queijo Artesanal", "BAKERY", "Minas Boa"),
    ("Açaí Orgânico Cremoso", "ICE_CREAM", "Amazônia Pura"),
    ("Hambúrguer Artesanal", "FAST_FOOD", "Brasa Sul"),
    ("Prato Executivo Regional", "RESTAURANT", "Mesa Brasil"),
    ("Cerveja Artesanal IPA", "BAR", "Maltaria Real"),
    ("Azeite Extravirgem", "SUPERMARKET", "Serra Alta"),
    ("Livro Crônicas Urbanas", "BOOKS", "Editora Sul"),
    ("Fone Sem Fio Studio", "TECHNOLOGY", "AudioMax"),
    ("Ração Premium Natural", "PET", "VidaPet"),
]

TAG_CODES: list[str] = [
    "ATENDIMENTO",
    "ENTREGA",
    "QUALIDADE",
    "PRECO",
    "AMBIENTE",
    "LIMPEZA",
    "SUPORTE",
    "TEMPO_DE_ESPERA",
    "CUSTO_BENEFICIO",
    "DURABILIDADE",
]

SEARCH_TERMS: list[str] = [
    "cafe",
    "acai",
    "pao",
    "sao",
    "restaurante",
    "padaria",
    "livraria",
    "hamburguer",
    "sp",
    "rio",
    "bh",
    "curitiba",
    "recife",
    "torra",
    "artesanal",
]


def det_uuid(seed: int, kind: str, index: int) -> str:
    """Gera UUIDv4 determinístico (RFC 4122) sem colisões para (seed, kind, index)."""
    raw = hashlib.sha256(f"rewit-load:{seed}:{kind}:{index}".encode("utf-8")).digest()[:16]
    b = bytearray(raw)
    b[6] = (b[6] & 0x0F) | 0x40
    b[8] = (b[8] & 0x3F) | 0x80
    return str(uuid.UUID(bytes=bytes(b)))


def sql_str(value: str | None) -> str:
    if value is None:
        return "NULL"
    return "'" + value.replace("'", "''") + "'"


def fmt_ts(epoch_seconds: int) -> str:
    dt = datetime.datetime.fromtimestamp(epoch_seconds, tz=datetime.timezone.utc)
    return dt.strftime("%Y-%m-%dT%H:%M:%SZ")


def decode_rewit_secret(raw_secret: str) -> bytes:
    """Espelha SecuritySecretValidator.decodeSecret para Base64 / Base64URL / UTF-8."""
    trimmed = raw_secret.strip()
    if not trimmed:
        raise ValueError("JWT_SECRET vazio.")
    b64_std = set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=")
    b64_url = set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_=")
    chars = set(trimmed)
    decoded: bytes | None = None
    if chars <= b64_std and ("-" not in chars and "_" not in chars):
        padded = trimmed + ("=" * ((4 - len(trimmed) % 4) % 4))
        try:
            decoded = base64.b64decode(padded, validate=True)
        except Exception:
            decoded = None
    elif chars <= b64_url:
        padded = trimmed + ("=" * ((4 - len(trimmed) % 4) % 4))
        try:
            decoded = base64.urlsafe_b64decode(padded)
        except Exception:
            decoded = None
    if decoded is None:
        decoded = trimmed.encode("utf-8")
    if len(decoded) < 32:
        raise ValueError("JWT_SECRET decodificado tem menos de 32 bytes.")
    return decoded


def b64url_nopad(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def sign_jwt_hs256(
    secret_bytes: bytes,
    user_id: str,
    role: str,
    iat_epoch: int,
    ttl_seconds: int,
    jti: str,
    issuer: str = "rewit-api",
    audience: str = "rewit-clients",
) -> str:
    """Assina JWT HS256 idêntico ao contrato de JwtTokenService.generateAccessToken."""
    header = {"alg": "HS256", "typ": "JWT"}
    payload = {
        "iss": issuer,
        "sub": user_id,
        "aud": audience,
        "role": role,
        "iat": iat_epoch,
        "exp": iat_epoch + ttl_seconds,
        "jti": jti,
    }
    h_seg = b64url_nopad(json.dumps(header, separators=(",", ":")).encode("utf-8"))
    p_seg = b64url_nopad(json.dumps(payload, separators=(",", ":")).encode("utf-8"))
    signing_input = f"{h_seg}.{p_seg}".encode("ascii")
    sig = hmac.new(secret_bytes, signing_input, hashlib.sha256).digest()
    return f"{h_seg}.{p_seg}.{b64url_nopad(sig)}"


def generate_synthetic_png_base64() -> str:
    """Gera PNG 16x16 válido em memória (sem dependências externas) para upload de mídia."""
    width, height = 16, 16
    raw_rows = bytearray()
    for y in range(height):
        raw_rows.append(0)  # filtro None
        for x in range(width):
            raw_rows.extend(((x * 16) & 0xFF, (y * 16) & 0xFF, 180, 255))

    def chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    idat = zlib.compress(bytes(raw_rows), level=6)
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")
    return base64.b64encode(png).decode("ascii")


def choose_cluster(rng: random.Random) -> tuple[float, float, str, str, float, float]:
    r = rng.random()
    acc = 0.0
    for cluster in CITY_CLUSTERS:
        acc += cluster[4]
        if r <= acc:
            return cluster
    return CITY_CLUSTERS[0]


def write_batch_inserts(
    out: Any,
    table_header: str,
    rows: list[str],
    batch_size: int = 500,
    suffix: str = ";",
) -> None:
    for start in range(0, len(rows), batch_size):
        chunk = rows[start : start + batch_size]
        out.write(table_header)
        out.write("\n  ")
        out.write(",\n  ".join(chunk))
        out.write(suffix + "\n\n")


def main() -> int:
    parser = argparse.ArgumentParser(description="Gerador determinístico de dataset sintético do Rewit")
    parser.add_argument("--dataset", choices=sorted(DATASET_PROFILES.keys()), default="small")
    parser.add_argument("--seed", type=int, default=20260402)
    parser.add_argument(
        "--reference-epoch",
        type=int,
        default=None,
        help="Epoch UTC de referência (padrão: relógio atual truncado ao minuto; fixe para reprodutibilidade byte-a-byte).",
    )
    parser.add_argument("--sql-out", required=True, help="Caminho do arquivo SQL gerado.")
    parser.add_argument("--manifest-out", required=True, help="Caminho do manifesto JSON determinístico.")
    parser.add_argument("--tokens-out", default=None, help="Caminho opcional do arquivo JSON com tokens JWT efêmeros.")
    parser.add_argument("--jwt-secret-env", default=None, help="Nome da variável de ambiente contendo JWT_SECRET.")
    parser.add_argument("--jwt-ttl-seconds", type=int, default=3600, help="TTL (s) dos JWTs sintéticos da rodada.")
    parser.add_argument("--jwt-iat-epoch", type=int, default=None, help="Epoch UTC de emissão (iat) dos JWTs.")
    args = parser.parse_args()

    cfg = DATASET_PROFILES[args.dataset]
    seed = args.seed
    rng = random.Random(seed)
    ref_epoch = args.reference_epoch if args.reference_epoch is not None else int(datetime.datetime.now(tz=datetime.timezone.utc).timestamp())
    # Timestamps das atividades nos últimos 4 dias (garante janela civil WEEK e MONTH ativas)
    activation_epoch = ref_epoch - (35 * 86400)

    n_users = cfg["users"]
    n_places = cfg["places"]
    n_products = cfg["products"]
    n_reviews = cfg["reviews"]
    n_mod_queue = cfg["moderation_queue"]
    n_checkins = cfg["check_ins"]
    n_reactions = cfg["reactions"]
    n_discussions = cfg["discussions"]
    n_review_tags = cfg["review_tags"]
    n_notifications = cfg["notifications"]

    # 1. Usuários sintéticos + 1 moderador dedicado (sem reviews/denúncias próprias)
    users: list[dict[str, Any]] = []
    social_cutoff = int(n_users * 0.80)
    ranking_cutoff = int(n_users * 0.80)
    for i in range(n_users):
        uid = det_uuid(seed, "user", i)
        pid = det_uuid(seed, "profile", i)
        handle = f"load_u{i:05d}"
        email = f"load-user-{i:05d}@loadtest.rewit.invalid"
        display_name = f"Usuário Carga {i:05d}"
        created_at = ref_epoch - (30 * 86400) + (i * 17)
        users.append(
            {
                "id": uid,
                "profile_id": pid,
                "email": email,
                "handle": handle,
                "display_name": display_name,
                "role": "USER",
                "show_in_rankings": i < ranking_cutoff,
                "has_follows": i < social_cutoff,
                "created_at": created_at,
            }
        )

    moderator = {
        "id": det_uuid(seed, "moderator", 0),
        "profile_id": det_uuid(seed, "moderator_profile", 0),
        "email": "load-mod-00001@loadtest.rewit.invalid",
        "handle": "load_mod00001",
        "display_name": "Moderador Carga 00001",
        "role": "MODERATOR",
        "show_in_rankings": False,
        "has_follows": False,
        "created_at": ref_epoch - (30 * 86400),
    }

    # 2. Places (com distribuição espacial BR e created_by_user_id para upload de mídia)
    places: list[dict[str, Any]] = []
    for i in range(n_places):
        place_id = det_uuid(seed, "place", i)
        base_lat, base_lon, city, state, _, radius_km = choose_cluster(rng)
        # 65% no núcleo denso (<= 2.5 km) + 35% na periferia (até radius_km)
        dist_km = rng.uniform(0.05, 2.5) if rng.random() < 0.65 else rng.uniform(2.5, radius_km)
        angle = rng.uniform(0.0, 2.0 * math.pi)
        dlat = (dist_km * math.cos(angle)) / 111.32
        dlon = (dist_km * math.sin(angle)) / (111.32 * math.cos(math.radians(base_lat)))
        lat = round(base_lat + dlat, 6)
        lon = round(base_lon + dlon, 6)
        cat_code, _ = INTEREST_CATEGORIES[i % len(INTEREST_CATEGORIES)]
        prefixes = PLACE_NAME_PREFIXES[cat_code]
        prefix = prefixes[i % len(prefixes)]
        neighborhood = NEIGHBORHOODS[state][i % len(NEIGHBORHOODS[state])]
        name = f"{prefix} {neighborhood} #{i:04d}"
        slug = f"load-place-{seed}-{i:05d}"
        address = f"Rua Sintética {neighborhood}, {100 + i}"
        owner_user = users[i % n_users]
        created_at = ref_epoch - (25 * 86400) + (i * 11)
        places.append(
            {
                "id": place_id,
                "name": name,
                "slug": slug,
                "category": cat_code,
                "address_text": address,
                "neighborhood": neighborhood,
                "city": city,
                "state": state,
                "lat": lat,
                "lon": lon,
                "validation_radius_meters": 150,
                "created_by_user_id": owner_user["id"],
                "created_by_user_index": i % n_users,
                "created_at": created_at,
            }
        )

    # 3. Products
    products: list[dict[str, Any]] = []
    for i in range(n_products):
        prod_id = det_uuid(seed, "product", i)
        pname, pcat, brand = PRODUCT_PREFIXES[i % len(PRODUCT_PREFIXES)]
        name = f"{pname} Lote {i:04d}"
        created_at = ref_epoch - (25 * 86400) + (i * 13)
        products.append(
            {
                "id": prod_id,
                "name": name,
                "brand": brand,
                "model": f"MOD-{i:04d}",
                "category": pcat,
                "created_at": created_at,
            }
        )

    # 4. Grafo social user_follows (80% sociais com 5..20 seguidos; 20% cold start sem seguidos)
    follows: list[tuple[str, str, str, int]] = []
    follow_set: set[tuple[int, int]] = set()
    # Top criadores têm mais seguidores (Zipf leve)
    creator_pool_size = max(10, int(n_users * 0.25))
    for u_idx in range(social_cutoff):
        target_count = rng.randint(5, min(20, n_users - 1))
        attempts = 0
        added = 0
        while added < target_count and attempts < target_count * 4:
            attempts += 1
            if rng.random() < 0.70:
                followed_idx = rng.randrange(0, creator_pool_size)
            else:
                followed_idx = rng.randrange(0, n_users)
            if followed_idx == u_idx or (u_idx, followed_idx) in follow_set:
                continue
            follow_set.add((u_idx, followed_idx))
            fid = det_uuid(seed, "follow", len(follows))
            ts = ref_epoch - (20 * 86400) + len(follows)
            follows.append((fid, users[u_idx]["id"], users[followed_idx]["id"], ts))
            added += 1

    # 5. Interesses V40 (user_interest_profiles + user_interests)
    user_interests: list[tuple[str, str, str, str, int]] = []
    for u_idx, u in enumerate(users):
        k = rng.randint(2, 5)
        chosen = rng.sample(INTEREST_CATEGORIES, k)
        for c_code, c_name in chosen:
            iid = det_uuid(seed, "interest", len(user_interests))
            user_interests.append((iid, u["id"], c_name, c_code, u["created_at"] + 60))

    # 6. Reviews ativas + targets (distribuição Zipf sobre locais; timestamps nos últimos 4 dias)
    reviews: list[dict[str, Any]] = []
    review_targets: list[dict[str, Any]] = []
    # Contadores para reconciliação de rateable_target_stats e user_reputation
    target_rating_sum: dict[str, float] = {}
    target_rating_count: dict[str, int] = {}
    user_active_reviews: dict[str, int] = {u["id"]: 0 for u in users}
    user_verified_reviews: dict[str, int] = {u["id"]: 0 for u in users}
    user_helpful_received: dict[str, int] = {u["id"]: 0 for u in users}
    user_distinct_targets: dict[str, set[str]] = {u["id"]: set() for u in users}

    hot_places = max(10, int(n_places * 0.20))
    for i in range(n_reviews):
        rid = det_uuid(seed, "review", i)
        # 60% de reviews de criadores mais ativos (enriquece Feed V2)
        if rng.random() < 0.60:
            author_idx = rng.randrange(0, creator_pool_size)
        else:
            author_idx = rng.randrange(0, n_users)
        author = users[author_idx]
        place_idx = rng.randrange(0, hot_places) if rng.random() < 0.55 else rng.randrange(0, n_places)
        place = places[place_idx]

        r_vis = rng.random()
        if r_vis < 0.85:
            visibility = "PUBLIC"
            is_anon = False
        elif r_vis < 0.95:
            visibility = "FOLLOWERS"
            is_anon = False
        else:
            visibility = "PUBLIC"
            is_anon = True

        # Timestamps nos últimos 4 dias (dentro da janela civil WEEK e MONTH)
        age_secs = rng.randint(60, 4 * 86400)
        created_at = ref_epoch - age_secs
        text = f"Experiência sintética #{i:05d} em {place['name']}: ótimo atendimento e ambiente agradável."

        reviews.append(
            {
                "id": rid,
                "user_id": author["id"],
                "user_idx": author_idx,
                "context_place_id": place["id"],
                "place_idx": place_idx,
                "experience_text": text,
                "is_anonymous": is_anon,
                "visibility": visibility,
                "status": "ACTIVE",
                "created_at": created_at,
            }
        )

        # Target principal: o próprio local (places.id == rateable_targets.id)
        rating_val = round(rng.choice([2.5, 3.0, 3.5, 4.0, 4.5, 5.0]), 1)
        rt_id = det_uuid(seed, "review_target", len(review_targets))
        review_targets.append(
            {
                "id": rt_id,
                "review_id": rid,
                "target_id": place["id"],
                "rating": rating_val,
                "comment": f"Nota para {place['name']}",
                "created_at": created_at,
            }
        )
        target_rating_sum[place["id"]] = target_rating_sum.get(place["id"], 0.0) + rating_val
        target_rating_count[place["id"]] = target_rating_count.get(place["id"], 0) + 1
        if not is_anon:
            user_active_reviews[author["id"]] += 1
            user_distinct_targets[author["id"]].add(place["id"])

        # 30% das reviews avaliam também um produto
        if rng.random() < 0.30:
            prod = products[rng.randrange(0, n_products)]
            p_rating = round(rng.choice([3.0, 3.5, 4.0, 4.5, 5.0]), 1)
            rt_pid = det_uuid(seed, "review_target", len(review_targets))
            review_targets.append(
                {
                    "id": rt_pid,
                    "review_id": rid,
                    "target_id": prod["id"],
                    "rating": p_rating,
                    "comment": f"Produto {prod['name']}",
                    "created_at": created_at + 1,
                }
            )
            target_rating_sum[prod["id"]] = target_rating_sum.get(prod["id"], 0.0) + p_rating
            target_rating_count[prod["id"]] = target_rating_count.get(prod["id"], 0) + 1
            if not is_anon:
                user_distinct_targets[author["id"]].add(prod["id"])

    # 6b. Fila dedicada de reviews UNDER_REVIEW para exercício seguro de rewit-mod-pool (benchmark)
    moderation_reviews: list[dict[str, Any]] = []
    for i in range(n_mod_queue):
        rid = det_uuid(seed, "mod_review", i)
        author = users[i % n_users]
        place = places[i % n_places]
        created_at = ref_epoch - (2 * 86400) + (i * 30)
        moderation_reviews.append(
            {
                "id": rid,
                "user_id": author["id"],
                "context_place_id": place["id"],
                "experience_text": f"Avaliação sintética reservada para fila de moderação #{i:04d}.",
                "is_anonymous": False,
                "visibility": "PUBLIC",
                "status": "UNDER_REVIEW",
                "created_at": created_at,
            }
        )
        rt_id = det_uuid(seed, "mod_review_target", i)
        review_targets.append(
            {
                "id": rt_id,
                "review_id": rid,
                "target_id": place["id"],
                "rating": 4.0,
                "comment": "Alvo da fila de moderação",
                "created_at": created_at,
            }
        )

    # 7. Check-ins VERIFIED (coordinates = NULL obrigatório pela V43!)
    # Respeita unicidade por review_id e limite de 1 check-in por (user, place) em 24h
    checkins: list[dict[str, Any]] = []
    seen_user_place_day: set[tuple[str, str, int]] = set()
    for rev in reviews:
        if len(checkins) >= n_checkins:
            break
        if rev["is_anonymous"] or rev["visibility"] != "PUBLIC":
            continue
        day_bucket = rev["created_at"] // 86400
        key = (rev["user_id"], rev["context_place_id"], day_bucket)
        if key in seen_user_place_day:
            continue
        seen_user_place_day.add(key)
        cid = det_uuid(seed, "checkin", len(checkins))
        distance = round(rng.uniform(3.0, 95.0), 2)
        checkins.append(
            {
                "id": cid,
                "review_id": rev["id"],
                "user_id": rev["user_id"],
                "place_id": rev["context_place_id"],
                "distance": distance,
                "verified_at": rev["created_at"],
            }
        )
        user_verified_reviews[rev["user_id"]] += 1

    # 8. Reações HELPFUL (voter_id != author_id obrigatório; reviews PUBLIC)
    public_reviews = [r for r in reviews if r["visibility"] == "PUBLIC"]
    reactions: list[dict[str, Any]] = []
    seen_reactions: set[tuple[str, str]] = set()
    attempts = 0
    while len(reactions) < n_reactions and attempts < n_reactions * 5:
        attempts += 1
        rev = public_reviews[rng.randrange(0, len(public_reviews))]
        voter = users[rng.randrange(0, n_users)]
        if voter["id"] == rev["user_id"]:
            continue
        pair = (rev["id"], voter["id"])
        if pair in seen_reactions:
            continue
        seen_reactions.add(pair)
        rx_id = det_uuid(seed, "reaction", len(reactions))
        ts = min(ref_epoch - 10, rev["created_at"] + rng.randint(5, 3600))
        reactions.append({"id": rx_id, "review_id": rev["id"], "user_id": voter["id"], "created_at": ts})
        if not rev["is_anonymous"]:
            user_helpful_received[rev["user_id"]] += 1

    # 9. Discussões (65% raízes, 35% respostas nível 1)
    discussions: list[dict[str, Any]] = []
    roots_by_review: dict[str, list[str]] = {}
    root_count = int(n_discussions * 0.65)
    for i in range(root_count):
        rev = public_reviews[i % len(public_reviews)]
        author = users[rng.randrange(0, n_users)]
        did = det_uuid(seed, "discussion", i)
        ts = min(ref_epoch - 5, rev["created_at"] + rng.randint(10, 7200))
        discussions.append(
            {
                "id": did,
                "review_id": rev["id"],
                "user_id": author["id"],
                "parent_id": None,
                "content": f"Comentário sintético raiz #{i:05d} sobre a avaliação.",
                "is_from_owner": author["id"] == rev["user_id"],
                "created_at": ts,
            }
        )
        roots_by_review.setdefault(rev["id"], []).append(did)

    root_reviews_list = list(roots_by_review.keys())
    for i in range(root_count, n_discussions):
        rev_id = root_reviews_list[(i - root_count) % len(root_reviews_list)]
        parent_id = roots_by_review[rev_id][0]
        author = users[rng.randrange(0, n_users)]
        did = det_uuid(seed, "discussion", i)
        ts = ref_epoch - rng.randint(5, 3600)
        discussions.append(
            {
                "id": did,
                "review_id": rev_id,
                "user_id": author["id"],
                "parent_id": parent_id,
                "content": f"Resposta sintética #{i:05d} ao comentário.",
                "is_from_owner": False,
                "created_at": ts,
            }
        )

    # 10. Place media (1 mídia primária ACTIVE por local; slots livres para upload até MAX_MEDIA_PER_PLACE=5)
    place_media: list[dict[str, Any]] = []
    for i, pl in enumerate(places):
        mid = det_uuid(seed, "place_media", i)
        sha = hashlib.sha256(f"load-place-media:{seed}:{i}".encode("utf-8")).hexdigest()
        place_media.append(
            {
                "id": mid,
                "place_id": pl["id"],
                "user_id": pl["created_by_user_id"],
                "object_key": f"places/{pl['id']}/{mid}.png",
                "size_bytes": 128,
                "width": 16,
                "height": 16,
                "content_sha256": sha,
                "created_at": pl["created_at"] + 10,
            }
        )

    # 11. Notifications sintéticas para GET /api/v1/me/notifications
    notifications: list[dict[str, Any]] = []
    for i in range(n_notifications):
        u = users[i % n_users]
        nid = det_uuid(seed, "notification", i)
        ts = ref_epoch - rng.randint(10, 86400)
        notifications.append(
            {
                "id": nid,
                "user_id": u["id"],
                "type": "REVIEW_HELPFUL" if i % 2 == 0 else "NEW_DISCUSSION",
                "title": "Interação sintética de carga",
                "content": f"Notificação sintética #{i:05d} para validação de listagem.",
                "read_at": fmt_ts(ts + 30) if i % 3 == 0 else None,
                "created_at": ts,
            }
        )

    # 12. Escrita do SQL determinístico
    sql_path = Path(args.sql_out)
    sql_path.parent.mkdir(parents=True, exist_ok=True)
    with sql_path.open("w", encoding="utf-8", newline="\n") as out:
        out.write("-- ==============================================================================\n")
        out.write(f"-- REWIT LOAD-TEST DETERMINISTIC SEED (dataset={args.dataset}, seed={seed})\n")
        out.write("-- Zero PII real. Executar exclusivamente no banco descartavel rewit_load.\n")
        out.write("-- ==============================================================================\n\n")
        out.write("BEGIN;\n\n")

        # Atualiza janela de ativação dos rankings para cobrir os dados da semana/mês (V42)
        out.write(
            f"UPDATE ranking_configurations SET value_timestamp = {sql_str(fmt_ts(activation_epoch))}, "
            f"updated_at = {sql_str(fmt_ts(ref_epoch))} WHERE key = 'rankings_activated_at';\n\n"
        )

        # Users (regulares + 1 moderador dedicado)
        user_rows = [
            f"({sql_str(u['id'])}, {sql_str(u['email'])}, NULL, 'LOCAL', NULL, TRUE, TRUE, "
            f"{sql_str(u['role'])}, 'ACTIVE', {sql_str(fmt_ts(u['created_at']))}, {sql_str(fmt_ts(u['created_at']))})"
            for u in [*users, moderator]
        ]
        write_batch_inserts(
            out,
            "INSERT INTO users (id, email, password_hash, auth_provider, provider_user_id, is_active, is_verified, role, account_status, created_at, updated_at) VALUES",
            user_rows,
        )

        # Profiles
        profile_rows = [
            f"({sql_str(u['profile_id'])}, {sql_str(u['id'])}, {sql_str(u['handle'])}, {sql_str(u['display_name'])}, "
            f"NULL, NULL, 0, FALSE, {'TRUE' if u['show_in_rankings'] else 'FALSE'}, "
            f"{sql_str(fmt_ts(u['created_at']))}, {sql_str(fmt_ts(u['created_at']))})"
            for u in [*users, moderator]
        ]
        write_batch_inserts(
            out,
            "INSERT INTO profiles (id, user_id, handle, display_name, bio, avatar_url, reputation_score, is_anonymous_default, show_in_rankings, created_at, updated_at) VALUES",
            profile_rows,
        )

        # Rateable targets (places + products)
        rt_rows = [
            f"({sql_str(p['id'])}, 'PLACE', {sql_str(fmt_ts(p['created_at']))})" for p in places
        ] + [
            f"({sql_str(p['id'])}, 'PRODUCT', {sql_str(fmt_ts(p['created_at']))})" for p in products
        ]
        write_batch_inserts(out, "INSERT INTO rateable_targets (id, target_type, created_at) VALUES", rt_rows)

        # Places (PostGIS GEOGRAPHY(Point, 4326))
        place_rows = [
            f"({sql_str(p['id'])}, {sql_str(p['name'])}, {sql_str(p['slug'])}, {sql_str(p['category'])}, "
            f"{sql_str('Local sintético para benchmark ' + p['name'])}, {sql_str(p['address_text'])}, "
            f"{sql_str(p['neighborhood'])}, {sql_str(p['city'])}, {sql_str(p['state'])}, 'BR', "
            f"ST_SetSRID(ST_MakePoint({p['lon']:.6f}, {p['lat']:.6f}), 4326)::geography, "
            f"{p['validation_radius_meters']}, 'USER', TRUE, {sql_str(p['created_by_user_id'])}, 'ACTIVE', "
            f"{sql_str(fmt_ts(p['created_at']))}, {sql_str(fmt_ts(p['created_at']))})"
            for p in places
        ]
        write_batch_inserts(
            out,
            "INSERT INTO places (id, name, slug, category, description, address_text, neighborhood, city, state, country, coordinates, validation_radius_meters, origin, is_verified, created_by_user_id, status, created_at, updated_at) VALUES",
            place_rows,
        )

        # Products
        product_rows = [
            f"({sql_str(p['id'])}, {sql_str(p['name'])}, {sql_str(p['brand'])}, {sql_str(p['model'])}, "
            f"{sql_str('Produto sintético para busca no catálogo')}, {sql_str(p['category'])}, 'ACTIVE', "
            f"{sql_str(fmt_ts(p['created_at']))}, {sql_str(fmt_ts(p['created_at']))})"
            for p in products
        ]
        write_batch_inserts(
            out,
            "INSERT INTO products (id, name, brand, model, description, category, status, created_at, updated_at) VALUES",
            product_rows,
        )

        # User follows
        follow_rows = [
            f"({sql_str(fid)}, {sql_str(u1)}, {sql_str(u2)}, {sql_str(fmt_ts(ts))})"
            for fid, u1, u2, ts in follows
        ]
        write_batch_inserts(
            out,
            "INSERT INTO user_follows (id, follower_user_id, followed_user_id, created_at) VALUES",
            follow_rows,
        )

        # User interest profiles + user interests (V40)
        uip_rows = [
            f"({sql_str(u['id'])}, {sql_str(fmt_ts(u['created_at'] + 60))}, {sql_str(fmt_ts(u['created_at']))}, {sql_str(fmt_ts(u['created_at'] + 60))})"
            for u in users
        ]
        write_batch_inserts(
            out,
            "INSERT INTO user_interest_profiles (user_id, onboarding_completed_at, created_at, updated_at) VALUES",
            uip_rows,
        )

        ui_rows = [
            f"({sql_str(iid)}, {sql_str(uid)}, {sql_str(cname)}, {sql_str(ccode)}, {sql_str(fmt_ts(ts))})"
            for iid, uid, cname, ccode, ts in user_interests
        ]
        write_batch_inserts(
            out,
            "INSERT INTO user_interests (id, user_id, interest_name, category_code, created_at) VALUES",
            ui_rows,
        )

        # Reviews (inseridas inicialmente com is_verified_on_site=FALSE; trigger V3 promove ao inserir check_ins VERIFIED)
        all_reviews = [*reviews, *moderation_reviews]
        review_rows = [
            f"({sql_str(r['id'])}, {sql_str(r['user_id'])}, {sql_str(r['context_place_id'])}, "
            f"{sql_str(r['experience_text'])}, {'TRUE' if r['is_anonymous'] else 'FALSE'}, FALSE, "
            f"{sql_str(r['status'])}, {sql_str(r['visibility'])}, "
            f"{sql_str(fmt_ts(r['created_at']))}, {sql_str(fmt_ts(r['created_at']))})"
            for r in all_reviews
        ]
        write_batch_inserts(
            out,
            "INSERT INTO reviews (id, user_id, context_place_id, experience_text, is_anonymous, is_verified_on_site, status, visibility, created_at, updated_at) VALUES",
            review_rows,
        )

        # Review targets
        rtarget_rows = [
            f"({sql_str(rt['id'])}, {sql_str(rt['review_id'])}, {sql_str(rt['target_id'])}, "
            f"{rt['rating']:.1f}, {sql_str(rt['comment'])}, {sql_str(fmt_ts(rt['created_at']))})"
            for rt in review_targets
        ]
        write_batch_inserts(
            out,
            "INSERT INTO review_targets (id, review_id, target_id, rating, specific_comment, created_at) VALUES",
            rtarget_rows,
        )

        # Check-ins VERIFIED (V43: coordinates obrigatoriamente NULL)
        checkin_rows = [
            f"({sql_str(c['id'])}, {sql_str(c['review_id'])}, {sql_str(c['user_id'])}, {sql_str(c['place_id'])}, "
            f"NULL, {c['distance']:.2f}, 'VERIFIED', {sql_str(fmt_ts(c['verified_at']))}, NULL)"
            for c in checkins
        ]
        write_batch_inserts(
            out,
            "INSERT INTO check_ins (id, review_id, user_id, place_id, coordinates, distance_to_centroid_meters, status, verified_at, rejection_reason) VALUES",
            checkin_rows,
        )

        # Review reactions (HELPFUL)
        reaction_rows = [
            f"({sql_str(rx['id'])}, {sql_str(rx['review_id'])}, {sql_str(rx['user_id'])}, 'HELPFUL', {sql_str(fmt_ts(rx['created_at']))})"
            for rx in reactions
        ]
        write_batch_inserts(
            out,
            "INSERT INTO review_reactions (id, review_id, user_id, reaction_type, created_at) VALUES",
            reaction_rows,
        )

        # Discussions
        disc_rows = [
            f"({sql_str(d['id'])}, {sql_str(d['review_id'])}, {sql_str(d['user_id'])}, {sql_str(d['parent_id'])}, "
            f"{sql_str(d['content'])}, {'TRUE' if d['is_from_owner'] else 'FALSE'}, 'ACTIVE', "
            f"{sql_str(fmt_ts(d['created_at']))}, {sql_str(fmt_ts(d['created_at']))})"
            for d in discussions
        ]
        write_batch_inserts(
            out,
            "INSERT INTO review_discussions (id, review_id, user_id, parent_id, content, is_from_owner, status, created_at, updated_at) VALUES",
            disc_rows,
        )

        # Review tags (referenciando tags da V1 por código)
        tag_pairs: list[tuple[str, str, str, int]] = []
        seen_rtags: set[tuple[str, str]] = set()
        for i in range(n_review_tags):
            rev = reviews[i % len(reviews)]
            tcode = TAG_CODES[(i // len(reviews) + i) % len(TAG_CODES)]
            if (rev["id"], tcode) in seen_rtags:
                continue
            seen_rtags.add((rev["id"], tcode))
            tag_pairs.append((det_uuid(seed, "review_tag", i), rev["id"], tcode, rev["created_at"]))

        for start in range(0, len(tag_pairs), 500):
            chunk = tag_pairs[start : start + 500]
            vals = ",\n  ".join(
                f"({sql_str(rtid)}::uuid, {sql_str(rid)}::uuid, {sql_str(tcode)}, {sql_str(fmt_ts(ts))}::timestamptz)"
                for rtid, rid, tcode, ts in chunk
            )
            out.write(
                "INSERT INTO review_tags (id, review_id, tag_id, source, confidence, created_at)\n"
                "SELECT v.id, v.review_id, t.id, 'USER', 1.00, v.created_at\n"
                "FROM (VALUES\n  "
                + vals
                + "\n) AS v(id, review_id, code, created_at)\n"
                "JOIN tags t ON t.code = v.code;\n\n"
            )

        # Rateable target stats (reconciliadas)
        stats_rows: list[str] = []
        for target_id in sorted(target_rating_count.keys()):
            cnt = target_rating_count[target_id]
            avg = round(target_rating_sum[target_id] / cnt, 2)
            stats_rows.append(f"({sql_str(target_id)}, {avg:.2f}, {cnt}, {sql_str(fmt_ts(ref_epoch))})")
        write_batch_inserts(
            out,
            "INSERT INTO rateable_target_stats (target_id, average_rating, reviews_count, last_calculated_at) VALUES",
            stats_rows,
        )

        # User reputation (reconciliada)
        rep_rows = [
            f"({sql_str(u['id'])}, 1, {user_active_reviews[u['id']]}, {user_verified_reviews[u['id']]}, "
            f"{user_helpful_received[u['id']]}, {len(user_distinct_targets[u['id']])}, {sql_str(fmt_ts(ref_epoch))})"
            for u in users
        ]
        write_batch_inserts(
            out,
            "INSERT INTO user_reputation (user_id, version, active_reviews, verified_reviews, helpful_votes_received, distinct_targets_reviewed, calculated_at) VALUES",
            rep_rows,
        )

        # Place media (primária)
        pm_rows = [
            f"({sql_str(m['id'])}, {sql_str(m['place_id'])}, {sql_str(m['user_id'])}, {sql_str(m['object_key'])}, "
            f"'IMAGE', 'image/png', {m['size_bytes']}, {m['width']}, {m['height']}, 'ACTIVE', TRUE, NULL, "
            f"{sql_str(m['content_sha256'])}, {sql_str(fmt_ts(m['created_at']))}, {sql_str(fmt_ts(m['created_at']))})"
            for m in place_media
        ]
        write_batch_inserts(
            out,
            "INSERT INTO place_media (id, place_id, user_id, object_key, media_type, mime_type, size_bytes, width, height, status, is_primary, idempotency_key, content_sha256, created_at, updated_at) VALUES",
            pm_rows,
        )

        # Notifications
        notif_rows = [
            f"({sql_str(n['id'])}, {sql_str(n['user_id'])}, {sql_str(n['type'])}, {sql_str(n['title'])}, "
            f"{sql_str(n['content'])}, NULL, {sql_str(n['read_at'])}, {sql_str(fmt_ts(n['created_at']))})"
            for n in notifications
        ]
        write_batch_inserts(
            out,
            "INSERT INTO notifications (id, user_id, notification_type, title, content, action_url, read_at, created_at) VALUES",
            notif_rows,
        )

        out.write("COMMIT;\n\n")
        for tbl in (
            "users",
            "profiles",
            "user_follows",
            "user_interests",
            "rateable_targets",
            "places",
            "products",
            "reviews",
            "review_targets",
            "check_ins",
            "review_reactions",
            "review_discussions",
            "review_tags",
            "rateable_target_stats",
            "user_reputation",
            "place_media",
            "notifications",
            "ranking_configurations",
            "outbox_messages",
        ):
            out.write(f"ANALYZE public.{tbl};\n")

    # 13. Manifesto determinístico (sem segredos nem PII)
    manifest: dict[str, Any] = {
        "schema_version": 1,
        "dataset": args.dataset,
        "seed": seed,
        "reference_epoch": ref_epoch,
        "counts": {
            "places": len(places),
            "products": len(products),
            "users": len(users),
            "moderators": 1,
            "user_follows": len(follows),
            "user_interests": len(user_interests),
            "reviews_active": len(reviews),
            "reviews_moderation_queue": len(moderation_reviews),
            "review_targets": len(review_targets),
            "check_ins": len(checkins),
            "review_reactions": len(reactions),
            "review_discussions": len(discussions),
            "review_tags": len(tag_pairs),
            "rateable_target_stats": len(stats_rows),
            "user_reputation": len(rep_rows),
            "place_media": len(place_media),
            "notifications": len(notifications),
        },
        "clusters": [
            {"city": c[2], "state": c[3], "lat": c[0], "lon": c[1]} for c in CITY_CLUSTERS
        ],
        "search_terms": SEARCH_TERMS,
        "synthetic_png_base64": generate_synthetic_png_base64(),
        "users": [
            {
                "id": u["id"],
                "handle": u["handle"],
                "has_follows": u["has_follows"],
                "show_in_rankings": u["show_in_rankings"],
            }
            for u in users
        ],
        "moderator": {
            "id": moderator["id"],
            "handle": moderator["handle"],
            "role": moderator["role"],
        },
        "places": [
            {
                "id": p["id"],
                "lat": p["lat"],
                "lon": p["lon"],
                "state": p["state"],
                "city": p["city"],
                "category": p["category"],
                "owner_user_id": p["created_by_user_id"],
                "owner_user_index": p["created_by_user_index"],
            }
            for p in places
        ],
        "public_reviews": [
            {
                "id": r["id"],
                "author_id": r["user_id"],
                "place_id": r["context_place_id"],
            }
            for r in public_reviews[: min(len(public_reviews), 500)]
        ],
        "moderation_queue": [
            {
                "review_id": r["id"],
                "author_id": r["user_id"],
            }
            for r in moderation_reviews
        ],
    }

    manifest_path = Path(args.manifest_out)
    manifest_path.parent.mkdir(parents=True, exist_ok=True)
    with manifest_path.open("w", encoding="utf-8", newline="\n") as mf:
        json.dump(manifest, mf, ensure_ascii=False, indent=2, sort_keys=True)
        mf.write("\n")

    # 14. Emissão opcional de tokens JWT HS256 aderentes ao contrato de JwtTokenService
    if args.tokens_out:
        if not args.jwt_secret_env:
            raise SystemExit("ERRO: --tokens-out exige --jwt-secret-env.")
        raw_secret = os.environ.get(args.jwt_secret_env, "")
        secret_bytes = decode_rewit_secret(raw_secret)
        iat_epoch = args.jwt_iat_epoch if args.jwt_iat_epoch is not None else int(datetime.datetime.now(tz=datetime.timezone.utc).timestamp())
        tokens_payload: dict[str, Any] = {
            "iat_epoch": iat_epoch,
            "ttl_seconds": args.jwt_ttl_seconds,
            "user_tokens": {
                u["id"]: sign_jwt_hs256(
                    secret_bytes=secret_bytes,
                    user_id=u["id"],
                    role="USER",
                    iat_epoch=iat_epoch,
                    ttl_seconds=args.jwt_ttl_seconds,
                    jti=det_uuid(seed, "jwt_user", idx),
                )
                for idx, u in enumerate(users)
            },
            "moderator_token": sign_jwt_hs256(
                secret_bytes=secret_bytes,
                user_id=moderator["id"],
                role="MODERATOR",
                iat_epoch=iat_epoch,
                ttl_seconds=args.jwt_ttl_seconds,
                jti=det_uuid(seed, "jwt_mod", 0),
            ),
        }
        tokens_path = Path(args.tokens_out)
        tokens_path.parent.mkdir(parents=True, exist_ok=True)
        fd = os.open(tokens_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as tf:
            json.dump(tokens_payload, tf, ensure_ascii=False)
            tf.write("\n")

    return 0


if __name__ == "__main__":
    sys.exit(main())
