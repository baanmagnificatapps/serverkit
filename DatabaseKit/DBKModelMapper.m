#import "DBKModelMapper.h"

#import "DBKDatabase.h"
#import "DBKResult.h"
#import "DBKRow.h"

NSString * const DBKModelMapperErrorDomain = @"DatabaseKit.ModelMapper";

static DBKResult *DBKExecuteModelQuery(id<DBKDeadlineDatabase> database,
                                      NSString *sql,
                                      NSArray *parameters,
                                      NSDate *deadline,
                                      NSError **error) {
    NSError *queryError = nil;
    DBKResult *result = [database execute:sql parameters:parameters deadline:deadline error:&queryError];
    if (result == nil && error != NULL) {
        *error = queryError;
    }
    return result;
}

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

+ (id)firstModelOfClass:(Class)modelClass
               database:(id<DBKDeadlineDatabase>)database
                    sql:(NSString *)sql
             parameters:(NSArray *)parameters
               deadline:(NSDate *)deadline
                  error:(NSError **)error {
    DBKResult *result = DBKExecuteModelQuery(database, sql, parameters, deadline, error);
    DBKRow *row = result.rows.firstObject;
    if (row == nil) {
        return nil;
    }
    return [self modelOfClass:modelClass fromRow:row error:error];
}

+ (NSArray *)modelsOfClass:(Class)modelClass
                  database:(id<DBKDeadlineDatabase>)database
                       sql:(NSString *)sql
                parameters:(NSArray *)parameters
                  deadline:(NSDate *)deadline
                     error:(NSError **)error {
    DBKResult *result = DBKExecuteModelQuery(database, sql, parameters, deadline, error);
    if (result == nil) {
        return nil;
    }
    return [self modelsOfClass:modelClass fromRows:result.rows error:error];
}

@end
