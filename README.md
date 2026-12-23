# Gestionale pasticceria

MVP del gestionale per [Officina del Dolce](https://www.officinadeldolce.it/): calendario ordini, scadenze, ricettario, magazzino e consumi per data.

Senza build: basta aprire i file nel browser.

- `index.html`: il gestionale.
- `ordina.html`: modulo per i clienti. Prepara un messaggio WhatsApp a campi fissi che il gestionale legge senza interpretazioni.

In `ordina.html`, `NUMERO` è vuoto apposta: WhatsApp chiede a chi inviare, così le prove non arrivano alla pasticceria. Prodotti e prezzi sono copiati lì: vanno aggiornati a mano finché non c'è il database.

## Cosa fa

- **Calendario**: ordini per giorno, da preparare entro 7 giorni, ingredienti in scadenza.
- **Ordini**: inserimento a mano, oppure bozza ricavata da un messaggio WhatsApp incollato. Le bozze non entrano in calendario finché non vengono confermate.
- **Ricettario**: dosi per prodotto, a mano o da CSV (`ricetta;resa;ingrediente;quantita;unita`, unità g, kg, ml, l, pz).
- **Magazzino**: scorte, minimi, scadenze, carichi e scarichi. Quando un ordine è "pronto" le scorte scendono; se si torna indietro risalgono.
- **Consumi**: ordini confermati × ricette in un periodo, confrontati con le scorte, con lista della spesa.

## Limiti attuali

- I dati stanno nel `localStorage` del browser: niente accesso da più dispositivi e nessun login. Usare "Dati e backup".
- Prodotti, prezzi e orari vengono dal sito (dicembre 2026). **Dosi, scorte e ordini iniziali sono inventati.**
- Shop e WhatsApp non sono collegati. La lettura dei messaggi usa regole semplici, non l'AI.

## Prossimi passi

1. **Supabase**, in un progetto separato, con login e RLS. L'accesso ai dati passa da `load()`/`save()`.
2. **Shop**: il sito usa WooCommerce, con il plugin "Simple Entry Booking" per la data di ritiro. Servono un webhook ordini e la verifica del campo in cui il plugin salva la data.
3. **WhatsApp**: API ufficiale di Meta verso una Edge Function, con un bot che propone il modulo (WhatsApp Flows o link a `ordina.html`). AI solo per i messaggi scritti a mano, sempre con conferma manuale.

Chiavi e dati dei clienti non vanno mai in questo repository.
