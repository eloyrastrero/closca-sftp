<div align="center">
  <img src="App/SFTPClient/Assets.xcassets/AppIcon.appiconset/icon-256.png" width="128" height="128" alt="Icona de Closca SFTP">
  <h1>Closca SFTP</h1>
  <p>Client SFTP de doble panell per al macOS. Natiu i de codi obert.</p>
  <p><a href="README.md">English</a> · <a href="README.es.md">Español</a> · Català</p>
  <p>
    <a href="https://github.com/eloyrastrero/closca-sftp/releases/latest"><img src="https://img.shields.io/github/v/release/eloyrastrero/closca-sftp?style=flat-square&label=download" alt="Última versió"></a>
    <img src="https://img.shields.io/badge/macOS-Apple%20Silicon-lightgrey?style=flat-square" alt="macOS, Apple Silicon">
    <a href="LICENSE"><img src="https://img.shields.io/github/license/eloyrastrero/closca-sftp?style=flat-square" alt="Llicència"></a>
  </p>
</div>

![La finestra de Closca: aquest Mac a l'esquerra, el servidor a la dreta i les transferències a sota](docs/screenshot.png)

El teu Mac a un costat, el servidor a l'altre. Copia arxius entre tots dos, compara dues carpetes i deixa'n una igual que l'altra, edita els arxius del servidor amb el teu propi editor i obre un terminal a la carpeta on ets. Pots continuar treballant mentre es copien.

Es connecta amb l'`ssh` que porta el macOS, així que fa servir les teves claus, el teu agent, el teu `known_hosts` i els servidors del teu `~/.ssh/config`.

> És una beta. Només s'ha provat amb el macOS 27 i amb Apple Silicon.

## Instal·lació

**Descàrrega.** Baixa el `.dmg` de [Releases](https://github.com/eloyrastrero/closca-sftp/releases/latest), obre'l i arrossega Closca a Aplicacions.

**O amb Homebrew.**

```
brew tap eloyrastrero/closca && brew trust eloyrastrero/closca && brew install closca-sftp
```

### La primera vegada que l'obris

El macOS no deixa obrir l'app perquè Apple no l'ha validada (*notarized*): per a això cal un compte de desenvolupador de pagament.

1. Obre l'app **Configuració del Sistema > Privacitat i seguretat**.
2. Desplaça't cap avall i fes clic a **Obre de tota manera**.

Només cal fer-ho un cop per versió.

## Comparar dues carpetes

![Comparació d'una carpeta d'aquest Mac amb una del servidor: cada fila diu si l'arxiu es pujaria, se substituiria, s'esborraria o no es tocaria](docs/compare.png)

Obre una carpeta a cada costat i prem **⇧⌘D**. Closca t'ensenya el que de debò és diferent: primer compara la mida i la data, i després llegeix els arxius que encara podrien ser iguals. Et diu què faria amb cadascun. Tria si vols pujar o baixar, marca el que vulguis i accepta.

`.git` i `node_modules` es deixen fora mentre no diguis el contrari. No canvia res fins que acceptes la llista, i el que només hi ha a l'altre costat no s'esborra si no ho marques. Al servidor no hi ha paperera: el que s'hi esborra no es pot recuperar.

## Què convé saber

- **Només SFTP.** Ni FTP, ni FTPS, ni S3, ni WebDAV.
- **En anglès, castellà i català.** Segueix l'idioma del teu Mac.
- **Les dreceres de teclat** són a **Ajuda > Dreceres de teclat**, adaptades al teu teclat.
- **Les contrasenyes que desis** van al clauer del macOS. Després d'actualitzar l'app, el macOS et demana un cop la contrasenya del Mac per deixar que les llegeixi.
- **Del teu `~/.ssh/config`** es llegeixen el servidor, l'usuari, el port, les claus, els algoritmes, els servidors de salt i `ProxyCommand`. Un `ProxyCommand` només s'executa després que l'hagis vist i permès. Els reenviaments i qualsevol altra opció que executi una ordre no s'apliquen, i el registre de la connexió ho diu.
- **Per comprovar una descàrrega**, compara el resultat de `shasum -a 256` sobre el `.dmg` amb el valor de les notes de la versió. Aquest valor també és al missatge de l'etiqueta del Git.

## Compilació

Cal l'Xcode. Provat amb l'Xcode 27.

```
git clone https://github.com/eloyrastrero/closca-sftp.git
cd closca-sftp
scripts/package.sh
```

La imatge de disc queda a `dist/`. Per treballar en el codi, obre `App/SFTPClient.xcodeproj`. El motor és el paquet de Swift de `Core/`; els tests s'executen amb `swift test`.

## Seguretat

[SECURITY.md](SECURITY.md) (en anglès) explica com avisar d'una vulnerabilitat i què fa i què no fa l'app.

## Contribucions

Pots avisar d'errors i proposar idees a les [issues](https://github.com/eloyrastrero/closca-sftp/issues). De moment no accepto contribucions de codi.

## Llicència

Copyright (C) 2026 Eloy Rastrero.

Closca es publica amb la llicència GNU General Public License, només en la versió 3 (GPL-3.0-only). Consulta [LICENSE](LICENSE). Es distribueix sense cap garantia.

La llicència no cobreix el nom ni la icona: un fork ha de fer servir els seus i conservar els avisos de copyright.
