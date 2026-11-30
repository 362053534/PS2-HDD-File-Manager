using System.Buffers.Binary;
using System.Text;
using PfsExplorerLite.Services;

internal static class ConnectionChecks
{
    public static void Run(Action<bool,string> expect)
    {
        const int games=500, count=games+3;
        var source=new HeaderSource(count);
        var reader=new ApaPartitionTableReader();
        var table=reader.ReadAsync(source,CancellationToken.None).GetAwaiter().GetResult();
        var pfs=table.BrowsablePfsPartitions;
        expect(source.Reads==count,"HDL-heavy overview traverses APA headers once");
        expect(pfs.Count==1,"500 HDL partitions and PFS subpartition are excluded without mount attempts");
        expect(PfsNameEncoding.ToDisplay(pfs[0].Name)=="+列传","raw APA listing preserves UTF8 bytes through shell wire names");
        expect(pfs[0].Name[^1]=='\u00a0',"APA listing preserves trailing UTF8 0xA0");
        expect(pfs[0].TotalBytes==256L*1024*1024,"exact local size includes the main and subpartition geometry");
        source.Corrupt=true;
        try { reader.ReadAsync(source,CancellationToken.None).GetAwaiter().GetResult();expect(false,"write layout must reread headers"); }
        catch(InvalidDataException) { expect(true,"write layout rereads and rejects corruption after overview"); }
    }
    private sealed class HeaderSource(int count):IApaSectorSource
    {
        public int Reads;
        public bool Corrupt;
        public long TotalBytes => (count+1L)*0x40000*512;
        public Task ReadSectorsAsync(ulong lba,int sectors,Memory<byte> destination,CancellationToken token)
        {
            token.ThrowIfCancellationRequested();Reads++;
            int index=checked((int)(lba/0x40000));
            if(sectors!=2 || index>=count || lba%0x40000!=0)throw new InvalidDataException("Unexpected fixture read");
            var data=destination.Span[..1024];data.Clear();
            BinaryPrimitives.WriteUInt32LittleEndian(data[4..],0x00415041);
            BinaryPrimitives.WriteUInt32LittleEndian(data[8..],index+1<count?(uint)(index+1)*0x40000:0);
            BinaryPrimitives.WriteUInt32LittleEndian(data[64..],(uint)lba);
            BinaryPrimitives.WriteUInt32LittleEndian(data[68..],0x40000);
            BinaryPrimitives.WriteUInt16LittleEndian(data[72..],index==0?(ushort)1:index==1||index==count-1?(ushort)0x100:(ushort)0x1337);
            if(index==1)
            {
                BinaryPrimitives.WriteUInt32LittleEndian(data[76..],1);
                BinaryPrimitives.WriteUInt32LittleEndian(data[512..],(uint)(count-1)*0x40000);
                BinaryPrimitives.WriteUInt32LittleEndian(data[516..],0x40000);
            }
            if(index==count-1)
            {
                BinaryPrimitives.WriteUInt16LittleEndian(data[74..],1);
                BinaryPrimitives.WriteUInt32LittleEndian(data[88..],0x40000);
                BinaryPrimitives.WriteUInt32LittleEndian(data[92..],1);
            }
            var name=index==0?"__mbr":index==1?"+列传":$"PP.HDL.{index}";
            Encoding.UTF8.GetBytes(name).CopyTo(data[16..]);
            uint sum=0;for(int offset=4;offset<1024;offset+=4)sum+=BinaryPrimitives.ReadUInt32LittleEndian(data[offset..]);
            BinaryPrimitives.WriteUInt32LittleEndian(data,sum);
            if(Corrupt && index==count-2)data[4]^=1;
            return Task.CompletedTask;
        }
    }
}
