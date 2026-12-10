<p align="center">
  <img src="mobile/assets/logos/LOGO-MAIN-CLARO.png" alt="Bocadoo" width="120">
</p>

<h1 align="center">Bocadoo</h1>

<p align="center">
  <b>Planes de almuerzo prepagados con QR para los restaurantes de menú ejecutivo de Quito.</b><br>
  Adiós a la libreta y a la cartulina de sellos: el comensal lleva su plan en el teléfono y la caja lo valida en un segundo.
</p>

<p align="center">
  <img alt="Flutter" src="https://img.shields.io/badge/Flutter-3-02569B?logo=flutter&logoColor=white">
  <img alt="Dart" src="https://img.shields.io/badge/Dart-3-0175C2?logo=dart&logoColor=white">
  <img alt="Android" src="https://img.shields.io/badge/Android-app-3DDC84?logo=android&logoColor=white">
  <img alt="Licencia MIT" src="https://img.shields.io/badge/licencia-MIT-8234C6">
</p>

---

## Contenido

- [El problema](#el-problema)
- [La solución](#la-solución)
- [Funcionalidades](#funcionalidades)
- [Descarga y prueba](#descarga-y-prueba)
- [Arquitectura](#arquitectura)
- [Tecnologías](#tecnologías)
- [Cómo ejecutar el proyecto](#cómo-ejecutar-el-proyecto)
- [Estructura del repositorio](#estructura-del-repositorio)
- [Integración y entrega continua](#integración-y-entrega-continua)
- [Estado actual y limitaciones](#estado-actual-y-limitaciones)
- [Protección de datos personales](#protección-de-datos-personales)
- [Equipo](#equipo)
- [Licencia](#licencia)
- [Créditos](#créditos)

---

## El problema

En Quito, cientos de restaurantes de menú ejecutivo venden **planes de almuerzo prepagados** (5, 15 o 20 almuerzos) a oficinistas y estudiantes. El control se lleva en una **libreta** o en una **cartulina de sellos**:

- el dueño no sabe con certeza cuántos almuerzos le quedan a cada cliente ni cuánto dinero tiene comprometido;
- las cartulinas se pierden, se dañan o se falsifican;
- en la hora pico la caja se congestiona anotando y sellando;
- el restaurante no tiene datos para decidir qué cocinar ni a quién avisar que su plan está por vencer.

## La solución

Bocadoo es una **app Android con dos perfiles** que digitaliza el plan prepagado:

| Comensal | Dueño del restaurante |
|---|---|
| Lleva sus planes en **Mi Pase**, con un **QR rotativo** que cambia cada 30 segundos. | Publica el **menú del día** en minutos. |
| Busca restaurantes cercanos con su menú de hoy, su precio y su aforo. | **Escanea** el QR y descuenta el almuerzo al instante, sin papel. |
| **Preordena** su almuerzo para no hacer fila. | Vende planes, cobra ventas sueltas (POS) y cuadra la caja. |
| Arma **pedidos grupales**: cada amigo elige su plato desde un enlace. | Lanza **ofertas flash** para vender el excedente del día. |
| Acumula **sellos** de fidelidad y califica su almuerzo. | Ve **sus números**: platos más pedidos, ingresos y clientes por renovar. |

**Modelo de negocio:** suscripción mensual del restaurante (SaaS), sin comisión por venta y con un mes de prueba gratis. El detalle financiero (supuestos, punto de equilibrio, VAN y TIR) está en la entrega del curso.

## Funcionalidades

**Acceso**
- Inicio de sesión por perfil (Comensal o Dueño) y registro de comensales y de restaurantes con su ubicación en el mapa.

**Comensal**
- *Mi Pase*: mazo de tarjetas con planes, preórdenes y pedidos grupales, cada uno con su QR.
- *Restaurantes*: búsqueda por ubicación y rango (500 m a 5 km), filtros, aforo en tiempo real (Libre, Concurrido, Lleno) y ruta a pie.
- *Preorden*: armado del almuerzo por tiempos (sopa, segundo, bebida, postre) con seguimiento del estado (Recibida, En cocina, Lista).
- *Planes*: solicitud de planes desde la app y activación al pagar en caja.
- *Pedido grupal*: mesa de 2 a 12 personas, enlace para invitar, elección individual de platos y un único QR para toda la mesa.
- *Ofertas flash*, *Club de sellos* (10 sellos = 1 almuerzo gratis), calificación "¿Qué tal hoy?" y tema claro u oscuro.

**Dueño**
- *Caja*: escáner de QR (plan, preorden o mesa), cobro suelto (POS) con cálculo de vuelto, venta de planes, pedidos en camino y cobro de mesas grupales.
- *Menú del día*: publicación por categorías y control de platos agotados.
- *Ofertas flash*: asistente de 3 pasos (platos, descuento y cupos, vigencia).
- *Planes y clientes*: creación y edición de planes y cartera de clientes.
- *Pasar cartulina*: migra los saldos de las tarjetas físicas a planes digitales.
- *Tus números*, *opiniones*, *cierre de caja* y *cuentas de cajero*.

El paso a paso con capturas está en el **Manual de usuario** (PDF) de la entrega del proyecto.

## Descarga y prueba

| Recurso | Enlace |
|---|---|
| APK para Android | [Releases del repositorio](https://github.com/Bocadoo-EC/bocadoo/releases) |
| API del backend | `https://bck-bocadoo.onrender.com` (REST, versión `/v1`) |

**Usuarios de prueba**

- **Modo demostración** (build con `BOCADOO_USE_MOCK=true`): cualquier correo y contraseña sirven. Elige *Comensal* o *Dueño* en la pantalla de inicio. Todos los datos son de ejemplo.
- **Modo API** (backend real): las cuentas de prueba de comensal y dueño se entregan junto con el enlace del APK.

> El backend usa el plan gratuito de Render: la primera petición después de un rato sin uso puede tardar entre 30 y 60 segundos.

## Arquitectura

```text
 ┌──────────────────────────┐   HTTPS / JSON (REST /v1)   ┌──────────────────────────┐
 │  App Flutter (Android)   │ ──────────────────────────▶ │  Backend NestJS (Render) │
 │  Comensal · Dueño        │ ◀────────────────────────── │  PostgreSQL              │
 └──────────────────────────┘   JWT + Idempotency-Key     └──────────────────────────┘
        │ caché local (shared_preferences) · tokens (secure storage)
        │ cámara (QR) · GPS · notificaciones locales
        ▼
   Mapas: OpenStreetMap + rutas a pie OSRM
```

La app sigue **Clean Architecture por módulo** (`presentation`, `domain`, `data`) con **MVVM** sobre Riverpod:

- **Repositorios con interfaz** (`ICustomerRepository`, `IOwnerRepository`): cada uno tiene una versión *mock* y una *API*. Las pantallas no saben de dónde vienen los datos.
- **Banderas de capacidades del backend**: si un endpoint aún no existe, la función se desactiva o usa un plan B; la app no se rompe.
- **El servidor decide lo importante**: precios, saldos, vencimientos y validez del QR se calculan en el backend.
- **Dinero en centavos enteros** para evitar errores de redondeo.
- **Idempotencia**: cada operación que mueve dinero envía un `Idempotency-Key`, así un reintento por mala señal no cobra dos veces.
- **Deshacer de 10 segundos** en caja: si el backend no tiene la operación inversa, la app espera antes de enviar.
- **Zona horaria `America/Guayaquil`** para el corte del día.
- **Seguridad**: JWT de corta duración con *refresh token* de un solo uso, tokens en `flutter_secure_storage`, roles (Comensal, Caja, Dueño) y errores en formato RFC 9457.

## Tecnologías

| Área | Herramienta |
|---|---|
| Framework | Flutter 3 · Dart 3 |
| Interfaz | Material Design 3 (tema claro y oscuro), tipografía Outfit |
| Estado | flutter_riverpod 3 |
| Navegación | go_router (rutas por rol, hojas inferiores y *deep links* `bocadoo://mesa/<id>`) |
| Red | dio 5 |
| Persistencia local | shared_preferences · flutter_secure_storage |
| QR | qr_flutter (generar) · mobile_scanner (leer, con ML Kit en Android) |
| Mapas y ubicación | flutter_map · latlong2 · geolocator |
| Notificaciones | flutter_local_notifications · timezone |
| Backend | NestJS · PostgreSQL · OpenAPI/Swagger, desplegado en Render |
| CI/CD | GitHub Actions · Dependabot |

## Cómo ejecutar el proyecto

**Requisitos:** Flutter estable (Dart `^3.14`), Android SDK y un emulador o un teléfono Android con depuración USB.

```bash
git clone https://github.com/Bocadoo-EC/bocadoo.git
cd bocadoo/mobile
flutter pub get
```

| Modo | Comando |
|---|---|
| Backend real (por defecto) | `flutter run` |
| Demostración sin internet | `flutter run --dart-define=BOCADOO_USE_MOCK=true` |
| Backend local | `flutter run --dart-define=BOCADOO_API_URL=http://10.0.2.2:3000` |
| APK de prueba | `flutter build apk --release --dart-define=BOCADOO_USE_MOCK=true` |

Variables opcionales: `BOCADOO_SUPPORT_WHATSAPP` y `BOCADOO_SUPPORT_URL` configuran el botón de soporte.

## Estructura del repositorio

```text
bocadoo/
├── mobile/                      App Flutter
│   ├── lib/
│   │   ├── main.dart
│   │   ├── core/                Infraestructura compartida
│   │   │   ├── config/          Modo mock/API y capacidades del backend
│   │   │   ├── contracts/       Modelos e interfaces de repositorio
│   │   │   ├── network/         Cliente dio, token, idempotencia, polling
│   │   │   ├── router/          go_router y deep links
│   │   │   ├── theme/ widgets/  Tokens de diseño y componentes
│   │   │   └── demo/ session/ location/ notifications/ analytics/ utils/
│   │   └── features/
│   │       ├── auth/            Inicio de sesión y registro
│   │       ├── customer/        Módulo del comensal
│   │       ├── owner/           Módulo del dueño
│   │       └── group_orders/    Pedido grupal (anfitrión e invitado)
│   ├── assets/                  Logos
│   └── test/
├── docs/                        Identidad de marca, API, especificaciones, CI/CD y tareas
├── .github/                     Flujos de CI/CD, Dependabot y plantilla de PR
├── GEMINI.md / AGENTS.md        Reglas del proyecto para el equipo y sus asistentes de IA
└── LICENSE
```

## Integración y entrega continua

- **CI** (`flutter-ci.yml`): validación del repositorio, `flutter pub get`, formato, análisis estático, pruebas con cobertura y APK de depuración como artefacto.
- **CD** (`flutter-cd.yml`): al publicar un tag `v*` genera APK por arquitectura, AAB para Google Play y `SHA256SUMS.txt`.
- **Dependabot** semanal para Flutter, Gradle y GitHub Actions.

Más detalle en [`docs/CICD.md`](docs/CICD.md).

## Estado actual y limitaciones

| Tema | Situación |
|---|---|
| Plataforma | Solo Android. Aún no está publicada en Google Play. |
| Pagos | Efectivo, transferencia y Deuna confirmados en caja; no hay pasarela de pago. |
| Reclamo de ofertas flash | Se publican y se ven en la app; el reclamo con pago está en integración. |
| Acceso con Google y recuperar contraseña | Pendientes en el backend; la app muestra un aviso. |
| Tiempo real | Consulta periódica (polling); todavía no hay notificaciones push. |
| Mapas | OpenStreetMap y OSRM públicos, adecuados para la demostración. |
| Pruebas automáticas | Cobertura baja; la verificación principal fue manual. |

## Protección de datos personales

Bocadoo trata solo los datos necesarios para prestar el servicio, conforme a la **Ley Orgánica de Protección de Datos Personales del Ecuador (LOPDP)**:

- **Qué datos:** nombre, correo, número de celular, ubicación aproximada para buscar locales cercanos e historial de planes, pedidos y validaciones. Del restaurante: nombre, responsable, RUC o cédula, contacto y dirección.
- **Para qué:** crear la cuenta, validar los almuerzos, mostrar locales cercanos y dar al restaurante el control de sus planes. No se venden ni se ceden datos a terceros.
- **Permisos del teléfono:** la **ubicación** se usa solo mientras eliges dónde almorzar; la **cámara**, solo en la caja para escanear.
- **Seguridad:** comunicación cifrada (HTTPS), contraseñas gestionadas por el backend, tokens en el almacenamiento seguro del sistema y QR rotativo validado en el servidor. La telemetría de uso no incluye datos personales.
- **Tus derechos:** puedes pedir el acceso, la rectificación o la eliminación de tus datos al equipo del proyecto.
- **Datos de prueba:** el modo demostración usa nombres y montos ficticios; no contiene datos de personas reales.

## Equipo

- James Rafael Arguello Cabrera
- Carlos Sebastián Galarza Quisphe
- Wismar Matteo Benitez Cayambe
- Ariel Mateo Morales Cantuña
- Ángel Gonzalo Loor Paucar

## Licencia

Distribuido bajo la licencia **MIT**. Consulta el archivo [`LICENSE`](LICENSE).

## Créditos

Proyecto académico de Emprendimiento Tecnológico (NRC 2667), PUCE, 2026. No es un producto oficial de la PUCE.
