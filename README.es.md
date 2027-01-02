<div align="center">
  <img src="App/SFTPClient/Assets.xcassets/AppIcon.appiconset/icon-256.png" width="128" height="128" alt="Icono de Closca SFTP">
  <h1>Closca SFTP</h1>
  <p>Cliente SFTP de doble panel para macOS. Nativo y de código abierto.</p>
  <p><a href="README.md">English</a> · Español · <a href="README.ca.md">Català</a></p>
  <p>
    <a href="https://github.com/eloyrastrero/closca-sftp/releases/latest"><img src="https://img.shields.io/github/v/release/eloyrastrero/closca-sftp?style=flat-square&label=download" alt="Última versión"></a>
    <img src="https://img.shields.io/badge/macOS-Apple%20Silicon-lightgrey?style=flat-square" alt="macOS, Apple Silicon">
    <a href="LICENSE"><img src="https://img.shields.io/github/license/eloyrastrero/closca-sftp?style=flat-square" alt="Licencia"></a>
  </p>
</div>

![La ventana de Closca: este Mac a la izquierda, el servidor a la derecha y las transferencias debajo](docs/screenshot.png)

Tu Mac a un lado, el servidor al otro. Copia archivos entre los dos, compara dos carpetas y deja una igual que la otra, edita los archivos del servidor con tu propio editor y abre una terminal en la carpeta en la que estás. Puedes seguir trabajando mientras se copian.

Se conecta con el `ssh` que trae macOS, así que usa tus claves, tu agente, tu `known_hosts` y los servidores de tu `~/.ssh/config`.

> Es una beta. Solo se ha probado en macOS 27 y con Apple Silicon.

## Instalar

**Descarga.** Baja el `.dmg` de [Releases](https://github.com/eloyrastrero/closca-sftp/releases/latest), ábrelo y arrastra Closca a Aplicaciones.

**O con Homebrew.**

```
brew tap eloyrastrero/closca && brew trust eloyrastrero/closca && brew install closca-sftp
```

### La primera vez que la abras

macOS no deja abrir la app porque no está notarizada por Apple: notarizarla exige una cuenta de desarrollador de pago.

1. Abre **Ajustes del Sistema > Privacidad y seguridad**.
2. Desplázate hacia abajo y pulsa **Abrir igualmente**.

Solo hay que hacerlo una vez por versión.

## Comparar dos carpetas

![Comparación de una carpeta de este Mac con una del servidor: cada fila dice si el archivo se subiría, se sustituiría, se borraría o no se tocaría](docs/compare.png)

Abre una carpeta en cada lado y pulsa **⇧⌘D**. Closca te enseña lo que de verdad es distinto: primero compara el tamaño y la fecha, y después lee los archivos que aún podrían ser iguales. Te dice qué haría con cada uno. Elige si quieres subir o bajar, marca lo que quieras y acepta.

`.git` y `node_modules` se dejan fuera mientras no digas lo contrario. Nada cambia hasta que aceptas la lista, y lo que solo está en el otro lado no se borra si no lo marcas. En el servidor no hay papelera: lo que se borra allí no se puede recuperar.

## Conviene saber

- **Solo SFTP.** Ni FTP, ni FTPS, ni S3, ni WebDAV.
- **En inglés, español y catalán.** Sigue el idioma de tu Mac.
- **Los atajos de teclado** están en **Ayuda > Atajos de teclado**, adaptados a tu teclado.
- **Las contraseñas que guardes** van al llavero de macOS. Después de actualizar la app, macOS te pide una vez la contraseña del Mac para dejar que las lea.
- **De tu `~/.ssh/config`** se leen el servidor, el usuario, el puerto, las claves, los algoritmos, los servidores de salto y `ProxyCommand`. Un `ProxyCommand` solo se ejecuta después de que lo hayas visto y permitido. Los reenvíos y cualquier otra opción que ejecute un comando no se aplican, y el registro de la conexión lo dice.
- **Para comprobar una descarga**, compara el resultado de `shasum -a 256` sobre el `.dmg` con el valor de las notas de la versión. Ese valor también está en el mensaje de la etiqueta de Git.

## Compilar

Hace falta Xcode. Probado con Xcode 27.

```
git clone https://github.com/eloyrastrero/closca-sftp.git
cd closca-sftp
scripts/package.sh
```

La imagen de disco queda en `dist/`. Para trabajar en el código, abre `App/SFTPClient.xcodeproj`. El motor es el paquete de Swift de `Core/`; sus tests se ejecutan con `swift test`.

## Seguridad

[SECURITY.md](SECURITY.md) (en inglés) explica cómo avisar de una vulnerabilidad y qué hace y qué no hace la app.

## Contribuir

Puedes avisar de errores y proponer ideas en las [issues](https://github.com/eloyrastrero/closca-sftp/issues). De momento no acepto contribuciones de código.

## Licencia

Copyright (C) 2026 Eloy Rastrero.

Closca se publica con la licencia GNU General Public License, solo en su versión 3 (GPL-3.0-only). Consulta [LICENSE](LICENSE). Se distribuye sin ninguna garantía.

La licencia no cubre el nombre ni el icono: un fork tiene que usar los suyos y conservar los avisos de copyright.
