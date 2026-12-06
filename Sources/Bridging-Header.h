//
//  Bridging-Header.h
//  EtsAnswerInjector
//
//  Exposes the C/ObjC primitives (worse_query sandbox escape + inode path leak)
//  to the Swift target.
//

#ifndef Bridging_Header_h
#define Bridging_Header_h

#import "worse_query.h"
#import "pathleak.h"

#endif /* Bridging_Header_h */
