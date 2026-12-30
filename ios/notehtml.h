// SPDX-License-Identifier: MIT
/* notehtml.h -- iOS's notes are HTML: as a text, and changed as a text */
#import <Foundation/Foundation.h>

/* the text of it, line by line as WebKit shows it */
NSString *nano_html_text(NSString *html);

/* The same HTML with another text.  What is not different stays as it is, with
 * its fonts and links; nil: not possible without losing some of them. */
NSString *nano_html_change(NSString *html, NSString *text);

/* a text as iOS's Notes writes it */
NSString *nano_html_new(NSString *text);
