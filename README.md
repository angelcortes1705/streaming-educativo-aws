# Parte 1 — Infraestructura base en AWS Academy

Plataforma de Streaming Educativo en Vivo · Diseño de Sistemas Escalables

Cada integrante tiene su propio Learner Lab, así que **cada quien despliega la misma base en su lab** y encima construye su parte. El script crea todo con CloudFormation, así que se borra y se vuelve a crear en minutos.

## Cómo desplegarla en tu lab (≈25 min, casi todo es espera)

1. Entra a AWS Academy → Learner Lab → **Start Lab** y espera a que el punto junto a "AWS" esté **verde**.
2. Da clic en **AWS** para abrir la consola. Arriba a la derecha abre **CloudShell** (icono `>_`).
   > ⚠️ No uses la terminal negra del lab (la de Vocareum): ahí la CLI no tiene las credenciales del lab y todo da `AccessDenied` con el rol `runserver`.
3. En CloudShell: **Actions → Upload file** → sube `streaming-base.sh`.
4. Corre:
   ```bash
   bash streaming-base.sh deploy
   ```
5. Al final verás las URLs y endpoints. Quedan guardados en `~/streaming-dev-outputs.env`:
   ```bash
   source ~/streaming-dev-outputs.env
   echo $AlbUrl $RtmpUrl $DbEndpoint $RedisEndpoint
   ```
6. **Antes de cerrar la sesión:** `bash streaming-base.sh pause`. Al volver: `bash streaming-base.sh resume`.

Otros comandos: `status` (salidas y prueba del ALB), `smoke` (lanza una tarea Fargate de prueba en la subred privada; `deploy` ya la corre al final) y `destroy` (borra todo; pide confirmación).

Resultado esperado al final del `deploy`:

```
== Prueba del ALB ==
Streaming Educativo - base desplegada. Faltan los servicios (parte 2).
✔ Fargate OK: bajó imagen pública por el NAT y escribió en CloudWatch Logs
```

Para la demo de alta disponibilidad (cuesta el doble, solo el día de la presentación):

```bash
MULTI_AZ=true REDIS_REPLICA=true bash streaming-base.sh deploy
```

## Qué crea

| Stack | Recursos |
|---|---|
| `streaming-dev-network` | VPC 10.0.0.0/16 en 2 AZ · subredes públicas (10.0.0-1.x), app (10.0.10-11.x) y datos (10.0.20-21.x) · IGW · 1 NAT Gateway · endpoints gateway de S3 y DynamoDB · SG en cadena: ALB → app/ingesta → RDS :5432 / Redis :6379 |
| `streaming-dev-platform` | Bucket `streaming-dev-media-<cuenta>` (versionado, cifrado, eventos a EventBridge, `hls/` expira en 1 día, `vod/` a Glacier a los 90) · 5 repos ECR (web, api, chat, ingest, subtitles) · cluster ECS Fargate · log groups `/streaming/dev/*` (30 días) · **ALB** con reglas `/api/*`→api:3000, `/socket.io/*`→chat:3001 (sticky), `/hls/*`→ingest:8080 · **NLB** TCP 1935 → ingest · SNS de alertas y de avisos de clase · **Cognito** (pool por email, client sin secreto, grupos `profesores` y `alumnos`) |
| `streaming-dev-data` | **RDS PostgreSQL** db.t3.micro gp2 cifrado, respaldos 7 días + PITR · **ElastiCache Redis 7** cache.t3.micro con TLS + AUTH y `volatile-lru` · **DynamoDB** `streaming-dev-chat` (PK `classId`, SK `ts`, on-demand, PITR) · secretos `streaming/dev/rds` y `streaming/dev/redis` en Secrets Manager |

## Lo que comprobamos en el lab (28 nov 2026)

| ✅ Funciona | ❌ Bloqueado | Cómo lo resolvemos |
|---|---|---|
| ECS Fargate hasta **4 vCPU / 8 GB** con LabRole | **CloudFront** | El ALB es la entrada única (web, API, chat y HLS). VOD con URLs prefirmadas de S3 |
| ALB, NLB, NAT, VPC endpoints | **IVS** | nginx-rtmp en Fargate → HLS |
| RDS **Multi-AZ** y Redis con **réplica + failover** | **Transcribe** | Whisper en Fargate (≤ 4 vCPU / 8 GB) |
| Cognito (pool, dominio, clients) | Crear roles IAM y OIDC | `LabRole` en todo; GitHub Actions con llaves temporales del lab |
| Lambda con LabRole, EventBridge, SNS, Secrets Manager, KMS, WAF, ACM | CodeBuild | Build en GitHub Actions |
| S3 en us-east-1 y us-west-2 (réplica) | Otras regiones | Solo us-east-1 / us-west-2 |

**HTTPS:** sin dominio propio no hay certificado público en ACM, así que el ALB queda en HTTP. Cognito no acepta callbacks HTTP para el login hospedado. Por eso el login se hace desde React con el SDK (SRP), sin redirección.

## Cómo se conecta la parte 2 a esta base

- Las task definitions usan `LabRole` como **task role** y **execution role** (`arn:aws:iam::<cuenta>:role/LabRole`).
- Subredes `AppSubnets`, SG `AppSg` (web/api/chat), `IngestSg` (nginx-rtmp) y `WorkerSg` (Whisper). Todo está en los *Exports* de CloudFormation (`streaming-dev-*`), así que un stack nuevo los importa con `Fn::ImportValue`.
- Puertos esperados: web **80**, API **3000** con `GET /api/health`, chat **3001** con `GET /health`, ingesta RTMP **1935** + HLS **8080** con `GET /health`.
- Credenciales: leer los secretos `streaming/dev/rds` (username, password, host, port, dbname) y `streaming/dev/redis` (token) con el SDK. Nunca van en el código.
- Imágenes: `aws ecr get-login-password | docker login ...` y push a `streaming-dev/<servicio>`. CloudShell no tiene Docker con daemon, así que el build va en GitHub Actions o en tu máquina.

## Costo aproximado (crédito del lab: 50 USD)

| Estado | Qué cobra | ≈ USD |
|---|---|---|
| Desplegada | NAT, ALB, NLB, RDS, Redis | 0.13/h → ~3/día |
| `pause` | ALB, NLB, Redis | ~1.5/día |
| `destroy` | nada | 0 |

Regla del equipo: **`pause` al terminar cada sesión, `destroy` si no la vas a usar en varios días.**
