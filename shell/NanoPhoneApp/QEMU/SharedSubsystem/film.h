/*
 * film.h -- can the nano play this video?  See film.c.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef FILM_H
#define FILM_H

/* Taken for DIR/films (nano7_vdec.c reads it): the lines about the videos that
 * the nano is to take for smaller ones. */
typedef struct Films {
    char *text;
    int n;
} Films;

/* false: it cannot.  host: the file */
int film_fits(Films *all, const char *host);

#endif
