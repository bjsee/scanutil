#ifndef CUVC_H
#define CUVC_H

// Liest und setzt UVC-Controls des CZUR ET24 Pro (04fc:6333) über IOKit.
// Rückgabe 0 bei Erfolg, sonst ein IOReturn-Wert oder -1 (Gerät nicht gefunden).
// Quelle des Vorgehens: prototype/uvc_controls.c, Dokumentation: docs/hardware-access.adoc.

int cuvc_get_sharpness(int *value, int *min, int *max, int *def);
int cuvc_set_sharpness(int value);

// Kopiert die Konfigurationsbeschreibung des Geräts (alle Interfaces, Endpunkte, UVC-Beschreibungen) nach `out`.
// Rückgabe: die Gesamtlänge in Bytes (auch wenn `capacity` kleiner ist), sonst ein negativer Wert (-1: Gerät nicht gefunden).
int cuvc_config_descriptor(unsigned char *out, int capacity);

// Meldet den Scanner am USB neu an (wie Abziehen und Einstecken des Kabels): Das Gerät wird geöffnet und neu enumeriert. Danach verschwindet
// es für einige Sekunden und kommt wieder. Rückgabe: 0 = angefordert; -1 = Gerät nicht gefunden; -2, -3 = Gerätezugriff nicht zu bekommen;
// sonst der IOReturn-Wert des Schritts, der scheiterte (Öffnen oder Neu-Anmelden).
int cuvc_reset_device(void);

#endif
