# Gestionale pasticceria

MVP del gestionale per [Officina del Dolce](https://www.officinadeldolce.it/): calendario ordini, scadenze, ricettario, magazzino e consumi per data.

Senza build: basta aprire i file nel browser.

- `index.html`: il gestionale.
- `ordina.html`: modulo per i clienti. Prepara un messaggio WhatsApp a campi fissi che il gestionale legge senza interpretazioni.

In `ordina.html`, `NUMERO` è vuoto apposta: WhatsApp chiede a chi inviare, così le prove non arrivano alla pasticceria. Prodotti e prezzi sono copiati lì: vanno aggiornati a mano finché non c'è il database.

## Cosa fa

- **Calendario**: ordini per giorno, da preparare entro 7 giorni, ingredienti in scadenza.
- **Ordini**: inserimento a mano, oppure bozza ricavata da un messaggio WhatsApp incollato. Le bozze non entrano in calendario finché non vengono confermate.
- **Stampa**: foglio per ordine, o per tutti gli ordini del giorno, con allergie e dosi ricalcolate sui pezzi ordinati.
- **Ricettario**: dosi per prodotto, a mano o da CSV (`ricetta;resa;ingrediente;quantita;unita`, unità g, kg, ml, l, pz).
- **Magazzino**: giacenza, impegnato e disponibile per articolo; lotti con scadenza; filtri sotto scorta, in scadenza, scaduti. Un ordine "pronto" consuma prima il lotto che scade prima, salta gli scaduti e registra i lotti usati; se torna indietro le quantità rientrano negli stessi lotti.
- **Semilavorati e prodotti finiti**: "Produci" scala gli ingredienti e carica un lotto. Ordini, consumi e stampa usano prima ciò che è già pronto, in ordine di ritiro, e la ricetta solo per la parte che manca. Le regole stanno due volte, in `schema.sql` (scarichi veri) e in `index.html` (previsioni e prova): vanno cambiate insieme.
- **Consumi**: ordini confermati × ricette in un periodo, confrontati con le scorte, con lista della spesa.

## Database

I dati stanno in un progetto Supabase dedicato, in `index.html` ci sono solo URL e chiave pubblica.

1. Authentication > Users: creare gli utenti (con "Auto Confirm User"). Disattivare le registrazioni libere.
2. SQL Editor: incollare ed eseguire `supabase/schema.sql`. Autorizza gli utenti già creati.
3. Aprire il gestionale, accedere, e dal Ricettario caricare i prodotti del sito.

Legge e scrive solo chi è nella tabella `staff`. Le scorte le aggiorna un trigger quando cambia lo stato di un ordine. "Prova con dati di esempio" non tocca il database.

## Limiti attuali

- Prodotti, prezzi e orari vengono dal sito (dicembre 2026). **Dosi, scorte e ordini di prova sono inventati.**
- Shop e WhatsApp non sono collegati. La lettura dei messaggi usa regole semplici, non l'AI.
- Serve la connessione: offline non si salva.

## Prossimi passi

1. **Pubblicazione** su un indirizzo web, per usarlo dal telefono.
2. **Shop**: il sito usa WooCommerce, con il plugin "Simple Entry Booking" per la data di ritiro. Servono un webhook ordini e la verifica del campo in cui il plugin salva la data.
3. **WhatsApp**: API ufficiale di Meta verso una Edge Function, con un bot che propone il modulo (WhatsApp Flows o link a `ordina.html`). AI solo per i messaggi scritti a mano, sempre con conferma manuale.

Chiavi e dati dei clienti non vanno mai in questo repository.
