// Store frames: what each image says and which capture it shows.
// render.py reads this file, so keep it plain JSON after "window.STORE =".
// Captures live outside git, in run/anachronano-appstore/<shots>/ (1206 x 2622).
window.STORE = {
  "shots": "screenshots",
  "langs": [
    "en"
  ],
  "formats": {
    "iphone-6.3": {
      "w": 1206,
      "h": 2622,
      "kind": "phone"
    }
  },
  "iphone-6.3": [
    {
      "id": "firmware-home-7G",
      "src": "01-firmware-home-7G",
      "title": {
        "en": "The nano still turns on."
      }
    },
    {
      "id": "cliopod-home",
      "src": "00-cliopod-home",
      "title": {
        "en": "Its apps live on iPhone too."
      }
    },
    {
      "id": "firmware-home-6G",
      "src": "05-firmware-home-6G",
      "title": {
        "en": "The square one, too."
      }
    },
    {
      "id": "replica-7G",
      "src": "02-replica-7G",
      "title": {
        "en": "No firmware yet? Try Replica."
      }
    },
    {
      "id": "files",
      "src": "03-files",
      "title": {
        "en": "Its disk, without a computer."
      }
    },
    {
      "id": "sync",
      "src": "04-sync",
      "title": {
        "en": "Bring your library along."
      }
    }
  ]
};
