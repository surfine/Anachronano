// SPDX-License-Identifier: MIT
/*
 * cities.h -- the nano's 205 cities (RetailOS 1.1.2, by its own numbers) in
 * iOS 5.1: the number in its city database (AppSupport's ALCityManager) and
 * the time zone it has there.  The three that iOS does not have, 1, 38 and
 * 199, are the best known ones of their zones.
 */
static const struct {
    unsigned short id;
    const char *zone;
} g_city[] = {
    { 0, "" },
    { 152, "America/Los_Angeles" },   /* 1 California */
    { 67, "America/Chicago" },        /* Chicago */
    { 119, "Pacific/Honolulu" },      /* Honolulu */
    { 12, "America/Anchorage" },      /* Anchorage */
    { 75, "US/Pacific" },             /* Cupertino */
    { 152, "America/Los_Angeles" },   /* Los Angeles */
    { 235, "US/Pacific" },            /* Portland */
    { 252, "US/Pacific" },            /* San Diego */
    { 256, "US/Pacific" },            /* San Francisco */
    { 273, "US/Pacific" },            /* 10 Seattle */
    { 306, "America/Vancouver" },     /* Vancouver */
    { 55, "America/Edmonton" },       /* Calgary */
    { 85, "America/Denver" },         /* Denver */
    { 228, "America/Phoenix" },       /* Phoenix */
    { 250, "US/Mountain" },           /* Salt Lake City */
    { 21, "US/Central" },             /* Austin */
    { 80, "US/Central" },             /* Dallas */
    { 107, "America/Guatemala" },     /* Guatemala */
    { 163, "America/Managua" },       /* Managua */
    { 170, "US/Central" },            /* 20 Memphis */
    { 173, "America/Mexico_City" },   /* Mexico City */
    { 178, "US/Central" },            /* Minneapolis */
    { 243, "America/Regina" },        /* Regina */
    { 258, "America/Costa_Rica" },    /* San José */
    { 261, "America/El_Salvador" },   /* San Salvador */
    { 282, "US/Central" },            /* St. Louis */
    { 291, "America/Tegucigalpa" },   /* Tegucigalpa */
    { 317, "America/Winnipeg" },      /* Winnipeg */
    { 19, "US/Eastern" },             /* Atlanta */
    { 42, "America/Bogota" },         /* 30 Bogotá */
    { 44, "US/Eastern" },             /* Boston */
    { 72, "US/Eastern" },             /* Columbus */
    { 86, "America/Detroit" },        /* Detroit */
    { 114, "America/Havana" },        /* Havana */
    { 121, "America/Indianapolis" },  /* Indianapolis */
    { 136, "US/Eastern" },            /* Knoxville */
    { 145, "America/Lima" },          /* Lima */
    { 199, "US/Eastern" },            /* 38 Manchester */
    { 174, "US/Eastern" },            /* Miami */
    { 185, "America/Montreal" },      /* 40 Montréal */
    { 199, "America/New_York" },      /* New York */
    { 213, "America/Toronto" },       /* Ottawa */
    { 219, "America/Panama" },        /* Panama */
    { 226, "US/Eastern" },            /* Philadelphia */
    { 234, "America/Port-au-Prince" }, /* Port-au-Prince */
    { 238, "America/Guayaquil" },     /* Quito */
    { 296, "America/Toronto" },       /* Toronto */
    { 315, "US/Eastern" },            /* Washington, D.C. */
    { 17, "America/Asuncion" },       /* Asunción */
    { 60, "America/Caracas" },        /* 50 Caracas */
    { 104, "America/Guyana" },        /* Georgetown */
    { 109, "America/Halifax" },       /* Halifax */
    { 142, "America/La_Paz" },        /* La Paz */
    { 259, "America/Puerto_Rico" },   /* San Juan */
    { 270, "America/Santiago" },      /* Santiago */
    { 271, "America/Santo_Domingo" }, /* Santo Domingo */
    { 281, "America/St_Johns" },      /* St. John's */
    { 46, "America/Sao_Paulo" },      /* Brasília */
    { 52, "America/Buenos_Aires" },   /* Buenos Aires */
    { 63, "America/Cayenne" },        /* 60 Cayenne */
    { 183, "America/Montevideo" },    /* Montevideo */
    { 206, "America/Godthab" },       /* Nuuk */
    { 221, "America/Paramaribo" },    /* Paramaribo */
    { 241, "America/Recife" },        /* Recife */
    { 246, "America/Sao_Paulo" },     /* Rio de Janeiro */
    { 272, "America/Sao_Paulo" },     /* São Paulo */
    { 105, "Atlantic/South_Georgia" }, /* Grytviken */
    { 232, "Atlantic/Azores" },       /* Ponta Delgada */
    { 76, "Europe/Dublin" },          /* Cork */
    { 2, "Africa/Accra" },            /* 70 Accra */
    { 25, "Africa/Bamako" },          /* Bamako */
    { 61, "Europe/London" },          /* Cardiff */
    { 73, "Africa/Conakry" },         /* Conakry */
    { 79, "Africa/Dakar" },           /* Dakar */
    { 91, "Europe/Dublin" },          /* Dublin */
    { 93, "Europe/London" },          /* Edinburgh */
    { 99, "Africa/Freetown" },        /* Freetown */
    { 146, "Europe/Lisbon" },         /* Lisbon */
    { 149, "Europe/London" },         /* London */
    { 182, "Africa/Monrovia" },       /* 80 Monrovia */
    { 201, "Africa/Nouakchott" },     /* Nouakchott */
    { 214, "Africa/Ouagadougou" },    /* Ouagadougou */
    { 244, "Atlantic/Reykjavik" },    /* Reykjavík */
    { 7, "Africa/Algiers" },          /* Algiers */
    { 9, "Europe/Amsterdam" },        /* Amsterdam */
    { 27, "Africa/Bangui" },          /* Bangui */
    { 33, "Europe/Belgrade" },        /* Belgrade */
    { 37, "Europe/Berlin" },          /* Berlin */
    { 49, "Europe/Brussels" },        /* Brussels */
    { 51, "Europe/Budapest" },        /* 90 Budapest */
    { 74, "Europe/Copenhagen" },      /* Copenhagen */
    { 89, "Africa/Douala" },          /* Douala */
    { 102, "Europe/Zurich" },         /* Geneva */
    { 135, "Africa/Kinshasa" },       /* Kinshasa */
    { 143, "Africa/Lagos" },          /* Lagos */
    { 148, "Europe/Ljubljana" },      /* Ljubljana */
    { 155, "Africa/Luanda" },         /* Luanda */
    { 160, "Europe/Madrid" },         /* Madrid */
    { 190, "Europe/Berlin" },         /* Munich */
    { 196, "Africa/Ndjamena" },       /* 100 Ndjamena */
    { 212, "Europe/Oslo" },           /* Oslo */
    { 222, "Europe/Paris" },          /* Paris */
    { 236, "Europe/Prague" },         /* Prague */
    { 239, "Africa/Casablanca" },     /* Rabat */
    { 248, "Europe/Rome" },           /* Roma (Rome) */
    { 285, "Europe/Stockholm" },      /* Stockholm */
    { 298, "Africa/Tripoli" },        /* Tripoli */
    { 299, "Africa/Tunis" },          /* Tunis */
    { 309, "Europe/Vienna" },         /* Vienna */
    { 314, "Europe/Warsaw" },         /* 110 Warsaw */
    { 323, "Europe/Zagreb" },         /* Zagreb */
    { 324, "Europe/Zurich" },         /* Zurich */
    { 8, "Asia/Amman" },              /* Amman */
    { 13, "Europe/Istanbul" },        /* Ankara */
    { 32, "Asia/Beirut" },            /* Beirut */
    { 50, "Europe/Bucharest" },       /* Bucharest */
    { 54, "Africa/Cairo" },           /* Cairo */
    { 59, "Africa/Johannesburg" },    /* Cape Town */
    { 113, "Africa/Harare" },         /* Harare */
    { 116, "Europe/Helsinki" },       /* 120 Helsinki */
    { 124, "Europe/Istanbul" },       /* Istanbul */
    { 126, "Asia/Jerusalem" },        /* Jerusalem */
    { 132, "Africa/Khartoum" },       /* Khartoum */
    { 133, "Europe/Kiev" },           /* Kiev */
    { 156, "Africa/Lusaka" },         /* Lusaka */
    { 167, "Africa/Maputo" },         /* Maputo */
    { 280, "Europe/Sofia" },          /* Sofia */
    { 4, "Africa/Addis_Ababa" },      /* Addis Ababa */
    { 11, "Indian/Antananarivo" },    /* Antananarivo */
    { 15, "Africa/Asmera" },          /* 130 Asmera */
    { 22, "Asia/Baghdad" },           /* Baghdad */
    { 82, "Asia/Damascus" },          /* Damascus */
    { 83, "Africa/Dar_es_Salaam" },   /* Dar es Salaam */
    { 87, "Africa/Djibouti" },        /* Djibouti */
    { 88, "Asia/Qatar" },             /* Doha */
    { 130, "Africa/Kampala" },        /* Kampala */
    { 164, "Asia/Bahrain" },          /* Manama */
    { 168, "Asia/Riyadh" },           /* Mecca */
    { 181, "Africa/Mogadishu" },      /* Mogadishu */
    { 186, "Europe/Moscow" },         /* 140 Moscow */
    { 194, "Africa/Nairobi" },        /* Nairobi */
    { 247, "Asia/Riyadh" },           /* Riyadh */
    { 269, "Asia/Aden" },             /* Sanaa */
    { 283, "Europe/Moscow" },         /* St. Petersburg */
    { 312, "Europe/Moscow" },         /* Volgograd */
    { 1, "Asia/Dubai" },              /* Abu Dhabi */
    { 191, "Asia/Muscat" },           /* Muscat */
    { 233, "Indian/Mauritius" },      /* Port Louis */
    { 308, "Indian/Mahe" },           /* Victoria */
    { 123, "Asia/Karachi" },          /* 150 Islamabad */
    { 162, "Indian/Maldives" },       /* Male */
    { 290, "Asia/Tashkent" },         /* Tashkent */
    { 321, "Asia/Yekaterinburg" },    /* Yekaterinburg */
    { 210, "Asia/Omsk" },             /* Omsk */
    { 78, "Asia/Dhaka" },             /* Dhaka */
    { 204, "Asia/Novosibirsk" },      /* Novosibirsk */
    { 31, "Asia/Shanghai" },          /* Beijing */
    { 58, "Asia/Shanghai" },          /* Canton */
    { 118, "Asia/Hong_Kong" },        /* Hong Kong */
    { 139, "Asia/Kuala_Lumpur" },     /* 160 Kuala Lumpur */
    { 166, "Asia/Manila" },           /* Manila */
    { 224, "Australia/Perth" },       /* Perth */
    { 275, "Asia/Shanghai" },         /* Shanghai */
    { 277, "Asia/Singapore" },        /* Singapore */
    { 288, "Asia/Taipei" },           /* Taipei */
    { 294, "Asia/Shanghai" },         /* Tientsin */
    { 301, "Asia/Ulaanbaatar" },      /* Ulaanbaatar */
    { 84, "Australia/Darwin" },       /* Darwin */
    { 5, "Australia/Adelaide" },      /* Adelaide */
    { 48, "Australia/Brisbane" },     /* 170 Brisbane */
    { 57, "Australia/Canberra" },     /* Canberra */
    { 106, "Pacific/Guam" },          /* Guam */
    { 117, "Australia/Hobart" },      /* Hobart */
    { 169, "Australia/Melbourne" },   /* Melbourne */
    { 287, "Australia/Sydney" },      /* Sydney */
    { 311, "Asia/Vladivostok" },      /* Vladivostok */
    { 180, "Asia/Magadan" },          /* Magadan */
    { 202, "Pacific/Noumea" },        /* Nouméa */
    { 10, "Asia/Anadyr" },            /* Anadyr */
    { 316, "Pacific/Auckland" },      /* 180 Wellington */
    { 3, "America/Adak" },            /* Adak */
    { 216, "Pacific/Pago_Pago" },     /* Pago Pago */
    { 292, "Asia/Tehran" },           /* Tehran */
    { 128, "Asia/Kabul" },            /* Kabul */
    { 66, "Asia/Calcutta" },          /* Chennai (Madras) */
    { 71, "Asia/Colombo" },           /* Colombo */
    { 137, "Asia/Calcutta" },         /* Kolkata (Calcutta) */
    { 189, "Asia/Calcutta" },         /* Mumbai (Bombay) */
    { 197, "Asia/Calcutta" },         /* New Delhi */
    { 131, "Asia/Katmandu" },         /* 190 Kathmandu */
    { 211, "Asia/Tokyo" },            /* Osaka */
    { 237, "Asia/Pyongyang" },        /* Pyongyang */
    { 274, "Asia/Seoul" },            /* Seoul */
    { 295, "Asia/Tokyo" },            /* Tokyo */
    { 318, "Asia/Yakutsk" },          /* Yakutsk */
    { 18, "Europe/Athens" },          /* Athens */
    { 346, "Asia/Rangoon" },          /* Rangoon */
    { 293, "Asia/Saigon" },           /* Ho Chi Minh City */
    { 67, "US/Central" },             /* 199 Des Moines */
    { 26, "Asia/Bangkok" },           /* 200 Bangkok */
    { 112, "Asia/Saigon" },           /* Hanoi */
    { 125, "Asia/Jakarta" },          /* Jakarta */
    { 138, "Asia/Krasnoyarsk" },      /* Krasnoyarsk */
    { 140, "Asia/Kuwait" },           /* Kuwait */
    { 227, "Asia/Phnom_Penh" },       /* Phnom Penh */
};
#define CITIES  (sizeof(g_city) / sizeof(g_city[0]))
#define CITY_LENT(i)    ((i) == 1 || (i) == 38 || (i) == 199)
