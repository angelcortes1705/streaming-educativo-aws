# Cómo contribuir

El repo es **público**: cualquiera puede clonarlo o descargarlo como ZIP, sin cuenta.

GitHub no deja que alguien sin permiso haga push directo, así que para **subir cambios** hay dos caminos:

1. **Fork + Pull Request (no necesita que nadie te agregue):**
   1. Dale al botón **Fork** arriba a la derecha.
   2. Haz tus cambios en tu fork, en una rama `feature/<lo-que-haces>`.
   3. Abre un Pull Request hacia `main` de este repo. Ángel lo revisa y lo mezcla.
2. **Colaborador directo:** pásale tu usuario de GitHub a Ángel para que te agregue en *Settings → Collaborators*. Así puedes hacer push de ramas sin fork.

## Convenciones

- Ramas: `main` ← `develop` ← `feature/*` (como en la presentación).
- Un PR por pieza: ingesta, API, chat, web, subtítulos, monitoreo.
- **Nunca subas** llaves de AWS, el archivo `~/streaming-dev-outputs.env` ni contraseñas. Las credenciales viven en Secrets Manager.
- Si cambias una plantilla de `infra/cloudformation/`, corre `cfn-lint` y vuelve a generar `streaming-base.sh`, porque las plantillas van embebidas al final del script.
