#import <Foundation/Foundation.h>
#import "Platform/SKJSON.h"

#define SDKVersion @SK_SDK_VERSION

NSDictionary *Documentation(NSString *prefix, NSString *topic);
NSDictionary *DatabaseSchema(NSString **failure);
NSArray *MigrationNames(NSString **failure);
NSDictionary *InspectProject(NSString *prefix, BOOL context, BOOL database, NSString **failure);
BOOL RunTests(NSString *prefix);
int ServeMCP(NSString *prefix, BOOL project, BOOL tests, BOOL database);
