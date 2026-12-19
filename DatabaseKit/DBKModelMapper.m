#import "DBKModelMapper.h"

#import "DBKRow.h"

NSString * const DBKModelMapperErrorDomain = @"DatabaseKit.ModelMapper";

@implementation DBKModelMapper

+ (id)modelOfClass:(Class)modelClass
           fromRow:(DBKRow *)row
             error:(NSError **)error {
    if (modelClass == Nil || ![modelClass conformsToProtocol:@protocol(DBKModel)]) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:DBKModelMapperErrorDomain
                                         code:DBKModelMapperErrorInvalidModelClass
                                     userInfo:@{
                NSLocalizedDescriptionKey: @"Model class must conform to DBKModel."
            }];
        }
        return nil;
    }

    id model = [[modelClass alloc] init];
    NSDictionary<NSString *, NSString *> *mappings =
        [(Class<DBKModel>)modelClass columnMappings];

    @try {
        [mappings enumerateKeysAndObjectsUsingBlock:^(NSString *column,
                                                      NSString *property,
                                                      BOOL *stop) {
            if (column.length == 0 || property.length == 0) {
                return;
            }
            id value = [row valueForColumn:column];
            if (value != nil) {
                [model setValue:value forKey:property];
            }
        }];
    } @catch (NSException *exception) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:DBKModelMapperErrorDomain
                                         code:DBKModelMapperErrorMappingFailed
                                     userInfo:@{
                NSLocalizedDescriptionKey: exception.reason ?: @"Model mapping failed."
            }];
        }
        return nil;
    }

    return model;
}

+ (NSArray *)modelsOfClass:(Class)modelClass
                  fromRows:(NSArray<DBKRow *> *)rows
                    error:(NSError **)error {
    NSMutableArray *models = [NSMutableArray arrayWithCapacity:rows.count];
    for (DBKRow *row in rows) {
        id model = [self modelOfClass:modelClass fromRow:row error:error];
        if (model == nil) {
            return nil;
        }
        [models addObject:model];
    }
    return [models copy];
}

@end
